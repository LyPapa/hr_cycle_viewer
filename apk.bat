call dart pub global run cider bump patch
rem call flutter build apk --release --split-per-abi 
rem call flutter build apk --release --target-platform android-arm64 --no-tree-shake-icons --android-skip-build-dependency-validation
call flutter build apk --release --target-platform android-arm64 --no-tree-shake-icons
call flutter install --release
copy build\app\outputs\flutter-apk\app-release.apk apk_cycle.apk
echo KÉSZ
