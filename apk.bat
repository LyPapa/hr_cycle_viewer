call dart pub global run cider bump patch
rem call flutter build apk --release --split-per-abi 
rem call flutter build apk --release --target-platform android-arm64 --no-tree-shake-icons --android-skip-build-dependency-validation
rem call flutter build apk --release --target-platform android-arm64 --no-tree-shake-icons
rem call flutter install --release
@echo off

call flutter build apk --release --target-platform android-arm64 --no-tree-shake-icons
if errorlevel 1 exit /b 1

"C:\Users\ly\AppData\Local\Android\sdk\platform-tools\adb.exe" install -r "build\app\outputs\flutter-apk\app-release.apk"
if errorlevel 1 exit /b 1
copy build\app\outputs\flutter-apk\app-release.apk apk_cycle.apk

echo KÉSZ
