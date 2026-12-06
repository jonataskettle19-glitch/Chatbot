"""Cliente S3-compatível para Cloudflare R2 (taxa ZERO de egress + 10 GB/mês grátis).

Política anti-desperdício:
- Frames efêmeros de câmera ao vivo (1 FPS / tripé) NÃO devem ser enviados ao R2 — ficam só em RAM.
- Apenas snapshots salvos pelo aluno, redações corrigidas, anexos de chat e áudios importantes vão ao R2.
- Lifecycle automático: `tmp/` expira em 1 dia, `snapshots/` em 7 dias (configurável) e uploads
  multipart incompletos são abortados em 3 dias.
"""

from __future__ import annotations

import os
import secrets
from datetime import datetime, timezone
from typing import Any, Dict, Optional

ALLOWED_PREFIXES = ("snapshots", "reviews", "essays", "attachments", "audio", "tmp")


class CloudflareR2Storage:
    """Wrapper leve e seguro para Cloudflare R2 via `boto3` (SigV4, `region_name='auto'`)."""

    def __init__(
        self,
        *,
        account_id: Optional[str] = None,
        access_key_id: Optional[str] = None,
        secret_access_key: Optional[str] = None,
        bucket: Optional[str] = None,
        public_url: Optional[str] = None,
    ) -> None:
        self.account_id = (account_id if account_id is not None else os.environ.get("R2_ACCOUNT_ID", "")).strip()
        self.access_key_id = (access_key_id if access_key_id is not None else os.environ.get("R2_ACCESS_KEY_ID", "")).strip()
        self.secret_access_key = (
            secret_access_key if secret_access_key is not None else os.environ.get("R2_SECRET_ACCESS_KEY", "")
        ).strip()
        self.bucket = (bucket if bucket is not None else os.environ.get("R2_BUCKET", "chatbot-media")).strip()
        self.public_url = (public_url if public_url is not None else os.environ.get("R2_PUBLIC_URL", "")).strip().rstrip("/")
        self._client: Any = None

    @property
    def endpoint_url(self) -> str:
        return f"https://{self.account_id}.r2.cloudflarestorage.com" if self.account_id else ""

    @property
    def configured(self) -> bool:
        return bool(self.account_id and self.access_key_id and self.secret_access_key and self.bucket)

    def status_dict(self) -> Dict[str, Any]:
        return {
            "provider": "cloudflare-r2",
            "configured": self.configured,
            "bucket": self.bucket if self.configured else "",
            "egress_fee": "$0.00 (zero egress)",
            "free_tier": "10 GB/mês · 1M Class A · 10M Class B",
            "policy": "Frames efêmeros ao vivo ficam apenas em RAM; só redações/anexos/snapshots salvos vão ao R2.",
            "missing_env_vars": [
                k
                for k, v in (
                    ("R2_ACCOUNT_ID", self.account_id),
                    ("R2_ACCESS_KEY_ID", self.access_key_id),
                    ("R2_SECRET_ACCESS_KEY", self.secret_access_key),
                )
                if not v
            ],
        }

    def _get_client(self) -> Any:
        if self._client is not None:
            return self._client
        if not self.configured:
            raise RuntimeError("Cloudflare R2 não configurado (defina R2_ACCOUNT_ID, R2_ACCESS_KEY_ID e R2_SECRET_ACCESS_KEY).")
        import boto3  # type: ignore
        from botocore.client import Config  # type: ignore

        self._client = boto3.client(
            "s3",
            endpoint_url=self.endpoint_url,
            aws_access_key_id=self.access_key_id,
            aws_secret_access_key=self.secret_access_key,
            region_name="auto",
            config=Config(signature_version="s3v4"),
        )
        return self._client

    def build_object_key(self, kind: str, extension: str = "jpg", user_id: str = "default") -> str:
        prefix = kind.strip().lower()
        if prefix not in ALLOWED_PREFIXES:
            prefix = "attachments"
        ext = "".join(ch for ch in extension.lower() if ch.isalnum())[:8] or "bin"
        uid = "".join(ch for ch in user_id.lower() if ch.isalnum() or ch in ("-", "_"))[:32] or "default"
        day = datetime.now(timezone.utc).strftime("%Y/%m/%d")
        return f"{prefix}/{uid}/{day}/{secrets.token_hex(12)}.{ext}"

    def upload_bytes(
        self,
        data: bytes,
        *,
        kind: str = "snapshots",
        content_type: str = "image/jpeg",
        extension: str = "jpg",
        user_id: str = "default",
        ephemeral_live_frame: bool = False,
    ) -> Dict[str, Any]:
        """Salva mídia intencional no R2. Rejeita frames efêmeros contínuos para proteger custo/Class A."""
        if ephemeral_live_frame:
            return {
                "stored": False,
                "reason": "ephemeral_live_frame_skipped",
                "bytes": len(data),
            }
        if not self.configured:
            return {
                "stored": False,
                "reason": "r2_not_configured",
                "bytes": len(data),
            }
        key = self.build_object_key(kind, extension=extension, user_id=user_id)
        client = self._get_client()
        client.put_object(
            Bucket=self.bucket,
            Key=key,
            Body=data,
            ContentType=content_type,
        )
        url = f"{self.public_url}/{key}" if self.public_url else self.presign_get_url(key, expires_seconds=3600)
        return {
            "stored": True,
            "bucket": self.bucket,
            "key": key,
            "bytes": len(data),
            "content_type": content_type,
            "url": url,
        }

    def presign_get_url(self, key: str, expires_seconds: int = 3600) -> str:
        if not self.configured:
            return ""
        client = self._get_client()
        return str(
            client.generate_presigned_url(
                "get_object",
                Params={"Bucket": self.bucket, "Key": key},
                ExpiresIn=max(60, min(604800, int(expires_seconds))),
            )
        )

    def ensure_lifecycle_policy(
        self,
        *,
        tmp_days: int = 1,
        snapshot_days: int = 7,
        abort_multipart_days: int = 3,
    ) -> Dict[str, Any]:
        """Aplica regras de expiração automática no bucket R2 via S3 Lifecycle API."""
        if not self.configured:
            return {"ok": False, "reason": "r2_not_configured"}
        config = {
            "Rules": [
                {
                    "ID": "expire-tmp-1d",
                    "Status": "Enabled",
                    "Filter": {"Prefix": "tmp/"},
                    "Expiration": {"Days": max(1, int(tmp_days))},
                },
                {
                    "ID": "expire-snapshots-7d",
                    "Status": "Enabled",
                    "Filter": {"Prefix": "snapshots/"},
                    "Expiration": {"Days": max(1, int(snapshot_days))},
                },
                {
                    "ID": "abort-incomplete-multipart",
                    "Status": "Enabled",
                    "Filter": {"Prefix": ""},
                    "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": max(1, int(abort_multipart_days))},
                },
            ]
        }
        client = self._get_client()
        client.put_bucket_lifecycle_configuration(Bucket=self.bucket, LifecycleConfiguration=config)
        return {"ok": True, "bucket": self.bucket, "rules": len(config["Rules"])}
