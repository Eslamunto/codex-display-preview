"""Generate reproducible DAT transport profiles for the same app."""
import plistlib
from pathlib import Path

config = Path(__file__).resolve().parents[1] / "ios" / "Config"
base = dict(
    CFBundleDevelopmentRegion="en", CFBundleDisplayName="Codex Display",
    CFBundleExecutable="$(EXECUTABLE_NAME)", CFBundleIdentifier="$(PRODUCT_BUNDLE_IDENTIFIER)",
    CFBundleInfoDictionaryVersion="6.0", CFBundleName="$(PRODUCT_NAME)", CFBundlePackageType="APPL",
    CFBundleShortVersionString="$(MARKETING_VERSION)", CFBundleVersion="$(CURRENT_PROJECT_VERSION)",
    # Existing Mac invitations and USB setup links can outlive an app update.
    CFBundleURLTypes=[dict(CFBundleTypeRole="Editor",CFBundleURLName="$(PRODUCT_BUNDLE_IDENTIFIER)",CFBundleURLSchemes=["codexdisplay","codexvision"])],
    MWDAT=dict(Analytics=dict(OptOut=True), AppLinkURLScheme="codexdisplay://",MetaAppID="0",ClientToken="",TeamID="$(DEVELOPMENT_TEAM)"),
    NSBluetoothAlwaysUsageDescription="Connect to your Meta glasses to use the camera and show short responses in the lens.",
    NSCameraUsageDescription="Preview the iPhone camera and share a chosen frame or a live view when you request it.",
    NSMicrophoneUsageDescription="Use the microphone during a voice session or when you tap to dictate a question.",
    NSSpeechRecognitionUsageDescription="Transcribe a spoken question on the phone for your review before sending it to Codex.",
    NSLocalNetworkUsageDescription="Connect to the paired Mac and receive camera frames from your glasses.",
    # iOS 17+ requires an ATS exception to evaluate the paired self-signed
    # leaf on CGNAT addresses. Endpoint still requires HTTPS and a SHA-256 pin.
    NSAppTransportSecurity=dict(NSExceptionDomains={
        "100.64.0.0/10": dict(NSExceptionAllowsInsecureHTTPLoads=True),
    }),
    NSBonjourServices=["_bonjour._tcp"], UIBackgroundModes=["bluetooth-central"],
    UILaunchScreen={}, UIUserInterfaceStyle="Dark", UISupportedInterfaceOrientations=["UIInterfaceOrientationPortrait"],
    LSRequiresIPhoneOS=True, ITSAppUsesNonExemptEncryption=False,
)
wifi = {"com.apple.developer.networking.HotspotConfiguration":True, "com.apple.developer.networking.wifi-info":True}
def save(path, contents):
    (config / path).write_bytes(plistlib.dumps(contents))
save("Info.plist",base)
save("Camera.entitlements",wifi)
save("Bluetooth.plist",dict(base,UIBackgroundModes=["bluetooth-central","external-accessory"],UISupportedExternalAccessoryProtocols=["com.meta.ar.wearable"]))
save("Bluetooth.entitlements",{})
save("Aware.plist",dict(base,NSAccessorySetupKitSupports=["WiFi"],WiFiAwareServices={"_meta-datax._tcp":{"Subscribable":{}}}))
save("Aware.entitlements",dict(wifi, **{"com.apple.developer.wifi-aware":["Subscribe"]}))
