"""Prepare Batvia Dub App Store profiles using an existing distribution identity.

Run only on the owner's ephemeral macOS CI runner. Never print keys, tokens,
certificate data, API error bodies or passwords. No certificates are created,
revoked or deleted; only missing Batvia Dub provisioning profiles are created.
"""
import base64
import datetime as dt
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request

ROOT = Path(os.environ["RUNNER_TEMP"])
TEAM = os.environ["TEAM_ID"]
GROUP = "group.com.batvia.dub"
CLOUD = os.environ.get("BATVIA_CLOUD_BUILD") == "1"
BUNDLES = ("com.batvia.dub",) if CLOUD else ("com.batvia.dub", "com.batvia.dub.shareextension", "com.batvia.dub.workspacewidget")
API = "https://api.appstoreconnect.apple.com"
GPU = "com.apple.developer.background-tasks.continued-processing.gpu"


def run(*args, data=None):
    p = subprocess.run(args, input=data, capture_output=True, timeout=180)
    if p.returncode:
        raise RuntimeError(f"Signing utility failed: {Path(args[0]).name} {args[1]}")
    return p.stdout


def b64url(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def jwt():
    now = int(time.time())
    def encoded(obj):
        return b64url(json.dumps(obj, separators=(",", ":")).encode())
    message = encoded(dict(alg="ES256", kid=os.environ["ASC_KEY_ID"], typ="JWT")) + b"." + encoded(dict(iss=os.environ["ASC_ISSUER_ID"], iat=now, exp=now+600, aud="appstoreconnect-v1"))
    der = run("openssl", "dgst", "-sha256", "-sign", str(ROOT / "asc_api_key.p8"), data=message)
    # P-256 DER signature: two positive ASN.1 INTEGERs, each <= 33 bytes.
    if len(der) < 8 or der[0] != 48 or der[1] != len(der)-2:
        raise RuntimeError("Unexpected ES256 signature")
    pos = 2
    raw = b""
    for _ in range(2):
        if der[pos] != 2:
            raise RuntimeError("Invalid ES256 integer")
        size = der[pos+1]
        value = der[pos+2:pos+2+size]
        if not value or value[0] & 128:
            raise RuntimeError("Invalid ES256 integer")
        raw += int.from_bytes(value, "big").to_bytes(32, "big")
        pos += size+2
    if pos != len(der):
        raise RuntimeError("Invalid ES256 signature length")
    return (message + b"." + b64url(raw)).decode()


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def request(path, body=None):
    url = path if path.startswith("https://") else API + path
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme != "https" or parsed.netloc != "api.appstoreconnect.apple.com" or not parsed.path.startswith("/v1/"):
        raise RuntimeError("Unexpected Apple API URL")
    req = urllib.request.Request(url, data=json.dumps(body).encode() if body is not None else None, headers={"Authorization": "Bearer " + jwt(), "Content-Type": "application/json", "Accept": "application/json"})
    try:
        with urllib.request.build_opener(NoRedirect()).open(req, timeout=60) as response:
            return json.load(response)
    except urllib.error.HTTPError as error:
        # Apple's error payload can echo request fields; never print it.
        raise RuntimeError(f"Apple API HTTP {error.code} at {parsed.path}; check key role and Apple identifiers") from None


def pages(path):
    while path:
        result = request(path)
        yield from result["data"]
        path = result.get("links", {}).get("next")


def query(path, params):
    return path + "?" + urllib.parse.urlencode(params)


def install_identity():
    if not re.fullmatch(r"[A-Z0-9]{10}", TEAM):
        raise RuntimeError("Invalid Apple Team ID")
    p12 = ROOT / "dub-signing.p12"
    kc = ROOT / "dub-signing.keychain-db"
    pwd = secrets.token_urlsafe(36)
    try:
        p12.write_bytes(base64.b64decode("".join(os.environ["DUB_SIGNING_P12_BASE64"].split()), validate=True))
        run("security", "create-keychain", "-p", pwd, str(kc))
        run("security", "set-keychain-settings", "-lut", "10800", str(kc))
        run("security", "unlock-keychain", "-p", pwd, str(kc))
        ca = ROOT / "AppleWWDRCAG3.cer"
        run("curl", "--fail", "--silent", "--show-error", "--location", "--max-time", "30", "https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer", "-o", str(ca))
        run("security", "import", str(ca), "-k", str(kc))
        run("security", "import", str(p12), "-P", os.environ["DUB_SIGNING_P12_PASSWORD"], "-t", "cert", "-f", "pkcs12", "-k", str(kc), "-T", "/usr/bin/codesign")
        run("security", "set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-k", pwd, str(kc))
        run("security", "list-keychains", "-d", "user", "-s", str(kc), str(Path.home() / "Library/Keychains/login.keychain-db"))
        found = re.findall(r'([A-F0-9]{40}) "Apple Distribution:[^"]+"', run("security", "find-identity", "-v", "-p", "codesigning", str(kc)).decode())
        if len(found) != 1:
            raise RuntimeError("Exactly one usable Apple Distribution identity required")
        return found[0]
    finally:
        p12.unlink(missing_ok=True)


def decode_profile(content, path):
    path.write_bytes(base64.b64decode(content))
    return plistlib.loads(run("security", "cms", "-D", "-i", str(path)))


def valid(profile, bundle, fingerprint):
    ent = profile.get("Entitlements", {})
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, dt.datetime):
        return False
    if expiry.tzinfo is None:
        expiry = expiry.replace(tzinfo=dt.timezone.utc)
    return (expiry > dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=1)
            and ent.get("application-identifier") == f"{TEAM}.{bundle}"
            and not ent.get("get-task-allow", False)
            and not profile.get("ProvisionedDevices")
            and not profile.get("ProvisionsAllDevices", False)
            and (bundle.endswith(".workspacewidget") or GROUP in ent.get("com.apple.security.application-groups", []))
            and any(hashlib.sha1(cert).hexdigest().upper() == fingerprint for cert in profile.get("DeveloperCertificates", [])))


def main():
    os.umask(0o077)
    fingerprint = install_identity()
    matches = []
    for cert in pages("/v1/certificates?limit=200"):
        attr = cert["attributes"]
        content = attr.get("certificateContent")
        if content and hashlib.sha1(base64.b64decode(content)).hexdigest().upper() == fingerprint:
            matches.append(cert["id"])
    if len(matches) != 1:
        raise RuntimeError("Installed certificate not uniquely found under this Apple API key")
    cert_id = matches[0]
    profiles = {}
    project = Path("mobile/ios/BatviaCloudApp/project.yml" if CLOUD else "mobile/ios/VoiceStudio/project.yml")
    config = project.read_text()
    dest = Path.home() / "Library/Developer/Xcode/UserData/Provisioning Profiles"
    dest.mkdir(parents=True, exist_ok=True)
    for i, bundle in enumerate(BUNDLES):
        ids = list(pages(query("/v1/bundleIds", {"filter[identifier]": bundle, "limit": 200})))
        ids = [row for row in ids if row["attributes"]["identifier"] == bundle]
        if len(ids) != 1:
            raise RuntimeError(f"Apple bundle ID not found: {bundle}")
        bid = ids[0]["id"]
        tmp = ROOT / f"dub-{i}.mobileprovision"
        selected = None
        for row in pages(query(f"/v1/bundleIds/{bid}/profiles", {"limit": 200})):
            attr = row["attributes"]
            if attr.get("profileState") != "ACTIVE" or attr.get("profileType") != "IOS_APP_STORE":
                continue
            content = attr.get("profileContent") or request(f"/v1/profiles/{row['id']}")["data"]["attributes"].get("profileContent")
            if not content:
                continue
            profile = decode_profile(content, tmp)
            if valid(profile, bundle, fingerprint):
                selected = profile
                break
        if selected is None:
            name = f"Batvia Dub Store {i} {os.environ['GITHUB_RUN_ID']}-{os.environ['GITHUB_RUN_ATTEMPT']}"
            result = request("/v1/profiles", {"data": {"type": "profiles", "attributes": {"name": name, "profileType": "IOS_APP_STORE"}, "relationships": {"bundleId": {"data": {"type": "bundleIds", "id": bid}}, "certificates": {"data": [{"type": "certificates", "id": cert_id}]}}}})
            row = result["data"]
            content = row["attributes"].get("profileContent") or request(f"/v1/profiles/{row['id']}")["data"]["attributes"]["profileContent"]
            selected = decode_profile(content, tmp)
        if not valid(selected, bundle, fingerprint):
            raise RuntimeError(f"Invalid App Store profile for {bundle}; check App Groups and certificate")
        uuid = selected["UUID"]
        if not re.fullmatch(r"[0-9A-Fa-f-]{36}", uuid):
            raise RuntimeError("Invalid profile UUID")
        (dest / f"{uuid}.mobileprovision").write_bytes(tmp.read_bytes())
        profiles[bundle] = uuid
        # Apply target-specific settings; no global provisioning override for Swift packages.
        marker = f"        PRODUCT_BUNDLE_IDENTIFIER: {bundle}\n"
        if config.count(marker) != 1:
            raise RuntimeError("Unexpected XcodeGen target layout")
        config = config.replace(marker, marker + f"        CODE_SIGN_STYLE: Manual\n        CODE_SIGN_IDENTITY: Apple Distribution\n        PROVISIONING_PROFILE_SPECIFIER: '{uuid}'\n")
        if not CLOUD and bundle == BUNDLES[0] and not selected["Entitlements"].get(GPU):
            # Keep normal foreground processing. Optional background GPU requires
            # Apple's entitlement; the existing scheduler handles denied grants.
            file = Path("mobile/ios/VoiceStudio/VoiceStudio.entitlements")
            ent = plistlib.loads(file.read_bytes())
            ent.pop(GPU, None)
            file.write_bytes(plistlib.dumps(ent))
            print("::warning::Profile lacks Background GPU Access; this beta will not request that signing entitlement.")
        print(f"Verified App Store profile: {bundle}")
        tmp.unlink(missing_ok=True)
    project.write_text(config)
    (ROOT / "dub-profiles.plist").write_bytes(plistlib.dumps(profiles))
    (ROOT / "dub-identity.txt").write_text(fingerprint)


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        # Only controlled error text; do not dump secret-bearing environment or API responses.
        print(f"::error::{exc if isinstance(exc, RuntimeError) else type(exc).__name__}")
        raise SystemExit(1) from None
