function Assert-Ok($name) {
  if ($LASTEXITCODE -ne 0) {
    Write-Error "Falha em $name (exit=$LASTEXITCODE)"
    exit $LASTEXITCODE
  }
}

python -m py_compile kaggle_heretic_server.py backend\render_proxy.py backend\supabase_store.py backend\voice_loop_helpers.py backend\chatbot_server.py backend\kaggle_controller.py backend\tts_sidecar_server.py
Assert-Ok "py_compile"
python -m pytest -v tests\
Assert-Ok "pytest"
python tests\pwa_touch_robot.py
Assert-Ok "pwa_touch_robot"
flutter analyze --no-fatal-infos
Assert-Ok "flutter analyze"
flutter test --reporter compact
Assert-Ok "flutter test"
Write-Host "ALL_TOUCH_ROBOTS_PASSED"
