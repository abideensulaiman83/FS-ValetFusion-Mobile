// lib/config/ios_background_location.dart
//
// iPhone background location - OFF since 1.3.20 (Dec 2026).
//
// Apple rejected the app under guideline 2.5.4: the reviewer could not find the feature that
// needs location in the background (it only starts when a driver dispatches a car, or a
// supervisor checks in). Until we resubmit with a screen recording that shows it, iPhone tracking
// runs only while the app is open on screen; Android is unchanged (foreground service).
//
// To turn it back on later:
//   1. set kIosBackgroundLocation = true below;
//   2. add <string>location</string> back to UIBackgroundModes in ios/Runner/Info.plist;
//   3. in App Store Connect > App Review Information > Notes, add a screen recording on a real
//      iPhone: driver dispatches a car, locks the phone, the guest tracking page keeps moving.
const bool kIosBackgroundLocation = false;
