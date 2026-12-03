#!/usr/bin/env python3
"""Build the installers published on GitHub Releases.

  ios      an unsigned .ipa that users sign themselves (AltStore, SideStore, Sideloadly, ...)
  mac      a Developer ID signed, notarized and stapled .dmg
  android  a release .apk signed with the keystore in android/keystore.properties

The Apple builds use the Google client in Config/Local.xcconfig; the Android build is recognised by
Google through its application ID and signing certificate (android/drivecinema.properties). Either
way people who install them can connect Google Drive without creating their own Google Cloud
project. Personal presets never ship: the cloud-download server, the source index and every preset
key are blanked here.

  python3 Scripts/package_release.py ios
  python3 Scripts/package_release.py mac --notary-profile drivecinema
  python3 Scripts/package_release.py android

The Mac build is signed by Xcode's automatic Developer ID signing (the Xcode account must be
allowed to use Developer ID certificates) and notarized with a notarytool profile created once by
  xcrun notarytool store-credentials drivecinema --apple-id <Apple ID> --team-id <Team ID>
"""
import argparse
import json
import pathlib
import plistlib
import shutil
import subprocess
import sys
import tempfile

root = pathlib.Path(__file__).resolve().parents[1]
output = root / 'Artifacts' / 'release'
# Command-line build settings override Config/Local.xcconfig.
BLANKED = ['DRIVECINEMA_SERVER', 'DRIVECINEMA_PREVIOUS_SERVER', 'GOOGLE_SERVER_CLIENT_ID',
           'TORRENTCLAW_SERVER', 'TORRENTCLAW_API_KEY', 'TMDB_ACCESS_TOKEN']
PRESET_KEYS = ['DriveCinemaServer', 'DriveCinemaPreviousServer', 'GIDServerClientID',
               'DriveCinemaTorrentClawServer', 'DriveCinemaTorrentClawKey', 'DriveCinemaTMDBToken']


def run(*command: str) -> None:
    print('+', ' '.join(command), flush=True)
    subprocess.run(command, cwd=root, check=True)


def archive(scheme: str, destination: str, path: pathlib.Path, *settings: str) -> pathlib.Path:
    shutil.rmtree(path, ignore_errors=True)
    run('xcodebuild', 'archive', '-project', 'maxuse.xcodeproj', '-scheme', scheme, '-configuration', 'Release',
        '-destination', destination, '-archivePath', str(path), '-derivedDataPath', str(root / '.build' / f'release-{scheme}'),
        *[f'{name}=' for name in BLANKED], *settings)
    apps = list((path / 'Products' / 'Applications').glob('*.app'))
    if len(apps) != 1:
        sys.exit(f'Expected one app in {path}')
    return apps[0]


def check_info(app: pathlib.Path) -> dict:
    plist = app / 'Contents' / 'Info.plist' if (app / 'Contents').is_dir() else app / 'Info.plist'
    info = plistlib.loads(plist.read_bytes())
    client = info.get('GIDClientID', '')
    if not client.endswith('.apps.googleusercontent.com') or 'UNCONFIGURED' in client:
        sys.exit('GOOGLE_CLIENT_ID is not set in Config/Local.xcconfig')
    leaked = [key for key in PRESET_KEYS if info.get(key)]
    if leaked:
        sys.exit('Personal presets would ship: ' + ', '.join(leaked))
    return info


def package_ios() -> None:
    app = archive('maxuse', 'generic/platform=iOS', root / '.build' / 'release' / 'DriveCinema-iOS.xcarchive',
                  'CODE_SIGNING_ALLOWED=NO', 'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGN_IDENTITY=')
    version = check_info(app)['CFBundleShortVersionString']
    output.mkdir(parents=True, exist_ok=True)
    ipa = output / f'DriveCinema-{version}.ipa'
    with tempfile.TemporaryDirectory() as staging:
        payload = pathlib.Path(staging) / 'Payload'
        payload.mkdir()
        shutil.copytree(app, payload / app.name, symlinks=True)
        ipa.unlink(missing_ok=True)
        subprocess.run(['zip', '-qry', str(ipa), 'Payload'], cwd=staging, check=True)
    print(f'Unsigned IPA: {ipa}')


def package_mac(profile: str, notarize: bool) -> None:
    app = archive('maxuseMac', 'generic/platform=macOS', root / '.build' / 'release' / 'DriveCinema-Mac.xcarchive',
                  'ENABLE_HARDENED_RUNTIME=YES')
    version = check_info(app)['CFBundleShortVersionString']
    exported = root / '.build' / 'release' / 'mac-export'
    shutil.rmtree(exported, ignore_errors=True)
    options = root / '.build' / 'release' / 'ExportOptions-mac.plist'
    options.write_bytes(plistlib.dumps({'method': 'developer-id', 'signingStyle': 'automatic', 'destination': 'export'}))
    run('xcodebuild', '-exportArchive', '-archivePath', str(app.parents[2]), '-exportPath', str(exported),
        '-exportOptionsPlist', str(options), '-allowProvisioningUpdates')
    signed = exported / app.name
    run('codesign', '--verify', '--deep', '--strict', '--verbose=2', str(signed))
    if notarize:
        # Staple the app itself, so it opens offline once copied out of the disk image.
        with tempfile.TemporaryDirectory() as staging:
            upload = pathlib.Path(staging) / 'DriveCinema.zip'
            run('ditto', '-c', '-k', '--keepParent', str(signed), str(upload))
            run('xcrun', 'notarytool', 'submit', str(upload), '--keychain-profile', profile, '--wait')
        run('xcrun', 'stapler', 'staple', str(signed))
        run('spctl', '--assess', '--type', 'execute', '--verbose', str(signed))

    output.mkdir(parents=True, exist_ok=True)
    dmg = output / f'DriveCinema-{version}-mac.dmg'
    with tempfile.TemporaryDirectory() as staging:
        shutil.copytree(signed, pathlib.Path(staging) / signed.name, symlinks=True)
        (pathlib.Path(staging) / 'Applications').symlink_to('/Applications')
        dmg.unlink(missing_ok=True)
        # hdiutil underestimates the size of a folder with large frameworks; give it room.
        size = sum(f.stat().st_size for f in pathlib.Path(staging).rglob('*') if f.is_file() and not f.is_symlink())
        run('hdiutil', 'create', '-volname', 'DriveCinema', '-srcfolder', staging, '-fs', 'HFS+',
            '-size', f'{size * 3 // 2 // 1_000_000 + 50}m', '-ov', '-format', 'UDZO', str(dmg))
    # Xcode may sign the app with a cloud-managed certificate; sign the image too when the key is local.
    identities = subprocess.run(['security', 'find-identity', '-v', '-p', 'codesigning'], capture_output=True, text=True).stdout
    local = next((line.split('"')[1] for line in identities.splitlines() if '"Developer ID Application:' in line), None)
    if local:
        run('codesign', '--sign', local, '--timestamp', str(dmg))
    print(f'Mac disk image: {dmg}' + ('' if notarize else ' (app not notarized)'))


def package_android() -> None:
    android = root / 'android'
    for name in ('drivecinema.properties', 'keystore.properties'):
        if not (android / name).is_file():
            sys.exit(f'android/{name} is missing (copy android/{name}.example)')
    if 'com.example.' in (android / 'drivecinema.properties').read_text():
        sys.exit('Set your own applicationId in android/drivecinema.properties')
    print('+ ./gradlew :app:assembleRelease', flush=True)
    subprocess.run(['./gradlew', '--no-daemon', ':app:assembleRelease'], cwd=android, check=True)
    built = android / 'app' / 'build' / 'outputs' / 'apk' / 'release'
    metadata = json.loads((built / 'output-metadata.json').read_text())
    element = metadata['elements'][0]
    apk = built / element['outputFile']
    if 'unsigned' in apk.name:
        sys.exit('The release APK is unsigned; check android/keystore.properties')
    output.mkdir(parents=True, exist_ok=True)
    target = output / f"DriveCinema-{element['versionName']}.apk"
    shutil.copy2(apk, target)
    print(f'Android APK: {target}')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('platform', choices=['ios', 'mac', 'android', 'all'])
    parser.add_argument('--notary-profile', default='drivecinema', help='notarytool keychain profile')
    parser.add_argument('--skip-notarize', action='store_true', help='sign the Mac build without notarizing it')
    args = parser.parse_args()
    if args.platform in ('ios', 'all'):
        package_ios()
    if args.platform in ('mac', 'all'):
        package_mac(args.notary_profile, not args.skip_notarize)
    if args.platform in ('android', 'all'):
        package_android()


if __name__ == '__main__':
    main()
