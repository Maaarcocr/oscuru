#!/usr/bin/env python3
"""App Store Connect API steps for shipping Oscuru to TestFlight from CI.

    asc.py prepare WORK_DIR CERT_SERIAL   bundle IDs, app record, profiles and next build number
    asc.py testers APP_ID                 an internal TestFlight group that gets every build
    asc.py share BUILD [WHAT_TO_TEST]     that build, once Apple has processed it, to the invited testers
    asc.py crashes OUT_DIR                TestFlight crash summaries in Actions, full logs only locally
    asc.py listing [CAPTURES] [--check]   the App Store listing (scripts/app-store/listing.json) and the
                                          screenshots in CAPTURES (compose.js's output); --check only reads
    asc.py submit [--check]               the waiting version, with its in-app purchases, to App Review
    asc.py prices                         what each credit pack sells for and brings in, in every
                                          territory, beside the model use it gives; reads only

Reads ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_PATH (the .p8 file). Prints no secrets.
`share` also reads OSCURU_PRIVACY_URL (the privacy policy's address, if not oscuru.com's),
OSCURU_TESTER_LIMIT (how many people the invitation link lets in, 20 unless set) and
OSCURU_PROCESSING_MINUTES (how long to wait for Apple to process the build, 60 unless set).
"""
import base64
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from functools import cache
from pathlib import Path

import jwt

BUNDLE_ID = "com.rudilosso.oscuru"
APP_NAME = "Oscuru"
# The extensions the app carries, each signed with its own App Store profile: (key for asc.env,
# bundle ID, name in the developer portal). They are optional: until both are registered and have
# a profile, the app is built without them (scripts/testflight.sh).
EXTENSIONS = [
    ("_CAPTURE", BUNDLE_ID + ".capture", "Oscuru Lock Screen camera"),
    ("_CONTROLS", BUNDLE_ID + ".controls", "Oscuru controls"),
]
API = "https://api.appstoreconnect.apple.com"


def token():
    with open(os.environ["ASC_KEY_PATH"]) as handle:
        key = handle.read()
    now = int(time.time())
    return jwt.encode(
        {"iss": os.environ["ASC_ISSUER_ID"], "iat": now, "exp": now + 1000, "aud": "appstoreconnect-v1"},
        key,
        algorithm="ES256",
        headers={"kid": os.environ["ASC_KEY_ID"], "typ": "JWT"},
    )


def call(method, path, body=None, query=None):
    url = API + path + ("?" + urllib.parse.urlencode(query) if query else "")
    data = json.dumps(body).encode() if body is not None else None
    request = urllib.request.Request(url, data=data, method=method, headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            text = response.read()
            return response.status, (json.loads(text) if text else {})
    except urllib.error.HTTPError as error:
        text = error.read()
        try:
            return error.code, json.loads(text)
        except ValueError:
            return error.code, {"errors": [{"detail": text.decode(errors="replace")[:300]}]}


def ok(status, reply, what):
    if status >= 300:
        details = "; ".join(e.get("detail") or e.get("title", "") for e in reply.get("errors", []))
        sys.exit(f"App Store Connect refused to {what} (HTTP {status}): {details}")
    return reply


def reason(reply):
    """What App Store Connect said was wrong, for the log."""
    return "; ".join(e.get("detail") or e.get("title", "") for e in reply.get("errors", [])) or "no details"


def notice(text):
    print(f"::notice::{text}", flush=True)


# How long to wait for the person to do what only they can do (accept Apple's agreement, create the
# app record) before giving up. Set by the workflow; 0 fails at once.
WAIT_SECONDS = int(os.environ.get("ASC_WAIT_MINUTES", "0")) * 60


def waiting(check, what, instructions):
    """Calls `check` until it returns something, telling the person once what to do meanwhile."""
    deadline = time.time() + WAIT_SECONDS
    told = False
    while True:
        result = check()
        if result is not None:
            return result
        if time.time() >= deadline:
            print(f"::error::{instructions}", flush=True)
            sys.exit(3)
        if not told:
            print(f"::warning::Waiting for {what}. {instructions}", flush=True)
            told = True
        time.sleep(30)


def prepare(work, serial):
    # 0. Apple refuses everything until the Account Holder accepts its latest agreement.
    def agreement():
        status, reply = call("GET", "/v1/bundleIds", query={"filter[identifier]": BUNDLE_ID, "limit": 200})
        if status == 403 and "agreement" in json.dumps(reply).lower():
            return None
        return ok(status, reply, "list bundle IDs")

    reply = waiting(
        agreement,
        "Apple's agreement",
        "Apple needs the Account Holder to accept its updated Developer Program agreement: on your iPhone open "
        "developer.apple.com/account in Safari, sign in, and tap Review and Agree on the banner.",
    )

    # 1. The bundle IDs. Registering needs an Admin key; otherwise the owner registers them by hand.
    #    The app's is waited for; an extension's is skipped, and the app is built without it.
    def register(identifier, name, required):
        def find_bundle():
            reply = ok(*call("GET", "/v1/bundleIds", query={"filter[identifier]": identifier, "limit": 200}), "list bundle IDs")
            matches = [b for b in reply["data"] if b["attributes"]["identifier"] == identifier]
            return matches[0]["id"] if matches else None

        bundle = find_bundle()
        if bundle:
            print(f"Bundle ID {identifier} is registered.")
            return bundle
        status, reply = call("POST", "/v1/bundleIds", {"data": {"type": "bundleIds", "attributes": {"identifier": identifier, "name": name, "platform": "IOS"}}})
        if status < 300:
            notice(f"Registered the bundle ID {identifier}.")
            return reply["data"]["id"]
        print(f"::warning::Could not register {identifier} (HTTP {status}): {reason(reply)}", flush=True)
        if not required:
            return None
        bundle = waiting(
            find_bundle,
            f"the bundle ID {identifier}",
            f"Register it once: developer.apple.com/account → Certificates, IDs & Profiles → Identifiers → + → App IDs → App → "
            f"description {name}, explicit bundle ID {identifier} → Continue → Register.",
        )
        print(f"Bundle ID {identifier} is registered.")
        return bundle

    bundles = {"": (BUNDLE_ID, APP_NAME, register(BUNDLE_ID, APP_NAME, True))}
    for key, identifier, name in EXTENSIONS:
        bundle = register(identifier, name, False)
        if bundle:
            bundles[key] = (identifier, name, bundle)

    # 2. The app record. Apple's API cannot create one: a person does, once.
    def app_record():
        reply = ok(*call("GET", "/v1/apps", query={"filter[bundleId]": BUNDLE_ID}), "look up the app")
        apps = [a for a in reply["data"] if a["attributes"]["bundleId"] == BUNDLE_ID]
        return apps[0]["id"] if apps else None

    app = waiting(
        app_record,
        "the App Store Connect app",
        f"Create Oscuru once in App Store Connect (appstoreconnect.apple.com in Safari): Apps → + → New App → iOS, "
        f"name {APP_NAME}, bundle ID {BUNDLE_ID}, SKU oscuru, full access. The build carries on by itself once it exists.",
    )
    print(f"App record found ({app}).")

    # 3. The distribution certificate from the owner's .p12, found by serial number.
    wanted = serial.upper().lstrip("0")
    certificate = None
    for kind in ("DISTRIBUTION", "IOS_DISTRIBUTION"):
        reply = ok(*call("GET", "/v1/certificates", query={"filter[certificateType]": kind, "limit": 200}), "list certificates")
        for item in reply["data"]:
            if item["attributes"].get("serialNumber", "").upper().lstrip("0") == wanted:
                certificate = item["id"]
    if not certificate:
        sys.exit("The distribution certificate in the .p12 is not on this team's App Store Connect account.")

    # 4. An App Store provisioning profile for each bundle ID and that certificate, whatever its name.
    def provision(identifier, name, bundle, required):
        def find_profile():
            reply = ok(
                *call("GET", "/v1/profiles", query={"filter[profileType]": "IOS_APP_STORE", "filter[profileState]": "ACTIVE", "include": "certificates,bundleId", "limit": 200}),
                "list profiles",
            )
            for item in reply["data"]:
                relationships = item.get("relationships", {})
                certificates = [c["id"] for c in relationships.get("certificates", {}).get("data", [])]
                bundle_data = relationships.get("bundleId", {}).get("data") or {}
                if certificate in certificates and bundle_data.get("id") == bundle:
                    status, full = call("GET", f"/v1/profiles/{item['id']}")
                    return ok(status, full, "read the profile")["data"]
            return None

        profile = find_profile()
        if profile is None:
            status, reply = call(
                "POST",
                "/v1/profiles",
                {
                    "data": {
                        "type": "profiles",
                        "attributes": {"name": f"{name} App Store (CI)", "profileType": "IOS_APP_STORE"},
                        "relationships": {
                            "bundleId": {"data": {"type": "bundleIds", "id": bundle}},
                            "certificates": {"data": [{"type": "certificates", "id": certificate}]},
                        },
                    }
                },
            )
            if status < 300:
                profile = reply["data"]
                notice(f"Created the App Store provisioning profile for {identifier}.")
            else:
                print(f"::warning::Could not create the profile for {identifier} (HTTP {status}): {reason(reply)}", flush=True)
                if not required:
                    return None
                profile = waiting(
                    find_profile,
                    f"the provisioning profile for {identifier}",
                    f"Create it once: developer.apple.com/account → Certificates, IDs & Profiles → Profiles → + → App Store Connect → Continue → "
                    f"App ID {name} ({identifier}) → Continue → the Apple Distribution certificate (the one Putia uses) → Continue → "
                    f"name {name} App Store → Generate. No need to download it.",
                )
        print(f"Provisioning profile for {identifier}: {profile['attributes']['name']}.")
        return profile

    profiles = {}
    for key, (identifier, name, bundle) in bundles.items():
        profile = provision(identifier, name, bundle, key == "")
        if profile is None:
            continue
        profiles[key] = profile["attributes"]["uuid"]
        filename = "profile" + key.lower().replace("_", "-") + ".mobileprovision"
        with open(os.path.join(work, filename), "wb") as handle:
            handle.write(base64.b64decode(profile["attributes"]["profileContent"]))

    # 5. The next build number: one more than any build uploaded so far, and no lower than
    # BUILD_NUMBER_FLOOR (the workflow's run number). A build Apple is still processing is not
    # listed yet, so two uploads a few minutes apart would otherwise both take the same number;
    # run numbers only go up.
    reply = ok(*call("GET", "/v1/builds", query={"filter[app]": app, "sort": "-uploadedDate", "limit": 20, "fields[builds]": "version"}), "list builds")
    numbers = [int(b["attributes"]["version"]) for b in reply["data"] if b["attributes"]["version"].isdigit()]
    floor = os.environ.get("BUILD_NUMBER_FLOOR", "0")
    build = max(max(numbers + [0]) + 1, int(floor) if floor.isdigit() else 0)

    with open(os.path.join(work, "asc.env"), "w") as handle:
        handle.write(f"APP_ID={app}\nBUILD_NUMBER={build}\n")
        for key, uuid in profiles.items():
            handle.write(f"PROFILE_UUID{key}={uuid}\n")
        with_extensions = all(key in profiles for key, _, _ in EXTENSIONS)
        handle.write(f"EXTENSIONS={'yes' if with_extensions else 'no'}\n")
    if not with_extensions:
        missing = ", ".join(identifier for key, identifier, _ in EXTENSIONS if key not in profiles)
        print(
            f"::warning::Building without the camera extensions (Camera Control, Action button, Control Center), as {missing} "
            "cannot be signed yet. Register each once: developer.apple.com/account → Certificates, IDs & Profiles → Identifiers → + → "
            "App IDs → App → explicit bundle ID. Then make an App Store profile for each with the Apple Distribution certificate Putia "
            "uses (Profiles → + → App Store Connect). The next build includes them.",
            flush=True,
        )
    print(f"Build number {build}.")


def testers(app):
    """Makes sure the team's members get every build in TestFlight, without anyone tapping anything."""
    reply = ok(*call("GET", f"/v1/apps/{app}/betaGroups", query={"limit": 50}), "list TestFlight groups")
    groups = [g for g in reply["data"] if g["attributes"].get("isInternalGroup")]
    if groups:
        group = groups[0]["id"]
        if not groups[0]["attributes"].get("hasAccessToAllBuilds"):
            call("PATCH", f"/v1/betaGroups/{group}", {"data": {"type": "betaGroups", "id": group, "attributes": {"hasAccessToAllBuilds": True}}})
    else:
        status, reply = call(
            "POST",
            "/v1/betaGroups",
            {
                "data": {
                    "type": "betaGroups",
                    "attributes": {"name": "Me", "isInternalGroup": True, "hasAccessToAllBuilds": True},
                    "relationships": {"app": {"data": {"type": "apps", "id": app}}},
                }
            },
        )
        if status >= 300:
            print("::warning::Could not create an internal TestFlight group; add yourself as an internal tester in App Store Connect → Oscuru → TestFlight.")
            return
        group = reply["data"]["id"]
        notice("Created the internal TestFlight group “Me”, with access to every build.")
    status, reply = call("GET", "/v1/users", query={"limit": 50})
    if status >= 300:
        print("::warning::This API key cannot list the team's users; add yourself to the internal TestFlight group in App Store Connect.")
        return
    for user in reply["data"]:
        attributes = user["attributes"]
        status, _ = call(
            "POST",
            "/v1/betaTesters",
            {
                "data": {
                    "type": "betaTesters",
                    "attributes": {"email": attributes["username"], "firstName": attributes.get("firstName") or "", "lastName": attributes.get("lastName") or ""},
                    "relationships": {"betaGroups": {"data": [{"type": "betaGroups", "id": group}]}},
                }
            },
        )
        print(f"Internal tester {'added' if status < 300 else 'already present or not added'} ({status}).")


# The invited testers: people outside the team, who join with the group's link.
GROUP_NAME = "Friends"
# site/pages/privacy.html, served by the oscuru-site Worker (site/README.md).
PRIVACY_URL = "https://oscuru.com/privacy"
BETA_DESCRIPTION = """Oscuru is a RAW camera and photo editor you talk to. Take RAW photos (one frame, or several the camera merges), or open RAW photos you already have, and tell the assistant what you want: it edits the photo with a photographer's tools and shows you each step. Nothing is generated: every pixel comes from the light the camera recorded.

The assistant runs on credits: in TestFlight, buy a pack in Settings (it is free here) and they are yours, on every iPhone with your Apple ID. There is no sign-up; your photos stay on your phone, and only the pictures the assistant looks at go to the AI model, through Oscuru's server.

What to try: shoot or import a RAW photo, ask for a look ("moody film", "make the sky pop"), ask for changes, save a style and apply it to other photos. With Frames on in Settings, the camera takes several frames: ask the assistant for less noise, more detail, a long exposure or a focus stack."""


def app_id():
    reply = ok(*call("GET", "/v1/apps", query={"filter[bundleId]": BUNDLE_ID}), "look up the app")
    apps = [a for a in reply["data"] if a["attributes"]["bundleId"] == BUNDLE_ID]
    if not apps:
        sys.exit("No App Store Connect app for " + BUNDLE_ID)
    return apps[0]["id"]


def share(build_number, what_to_test=None):
    """Gives a build to the invited testers: once Apple has processed it, it joins the external
    group (made the first time, with an invitation link that lets in OSCURU_TESTER_LIMIT people)
    and goes to Apple's beta review, which external testers need. What only the owner can give
    (their contact details and the review notes) is left to them in App Store
    Connect: this only says what is still missing. What the API key is not allowed to do (it needs
    the App Manager role for most of this) is said, and the rest still done; it never fails the run."""
    app = app_id()
    limit = int(os.environ.get("OSCURU_TESTER_LIMIT") or 20)
    missing = []
    refused = []

    def attempt(result, what):
        status, reply = result
        if status < 300:
            return reply if reply else {}
        refused.append(f"{what} (HTTP {status}: {reason(reply)})")
        return None

    def finish():
        if refused:
            print("::warning::The App Store Connect key could not: " + "; ".join(refused) + ". A key with the App Manager role can.")
        if missing:
            notice("Still needed in App Store Connect (Oscuru → TestFlight → Test Information): " + "; ".join(missing) + ".")

    # What testers read about the beta, and where its privacy policy is. The feedback email is the owner's to give.
    privacy = (os.environ.get("OSCURU_PRIVACY_URL") or PRIVACY_URL).strip()
    wanted = {"description": BETA_DESCRIPTION, "privacyPolicyUrl": privacy}
    reply = attempt(call("GET", f"/v1/apps/{app}/betaAppLocalizations"), "read the beta's description")
    attributes = {}
    if reply is not None:
        localizations = reply.get("data", [])
        english = next((l for l in localizations if l["attributes"].get("locale", "").startswith("en")), localizations[0] if localizations else None)
        if english:
            attributes = dict(english["attributes"])
            changed = {k: v for k, v in wanted.items() if attributes.get(k) != v}
            if changed and attempt(
                call("PATCH", f"/v1/betaAppLocalizations/{english['id']}", {"data": {"type": "betaAppLocalizations", "id": english["id"], "attributes": changed}}),
                "write the beta's description",
            ) is not None:
                attributes.update(changed)
        else:
            body = {"data": {"type": "betaAppLocalizations", "attributes": {"locale": "en-US", **wanted}, "relationships": {"app": {"data": {"type": "apps", "id": app}}}}}
            if attempt(call("POST", "/v1/betaAppLocalizations", body), "write the beta's description") is not None:
                attributes = dict(wanted)
    if not attributes.get("description"):
        missing.append("a beta description")
    if not attributes.get("feedbackEmail"):
        missing.append("a feedback email")
    if not attributes.get("privacyPolicyUrl"):
        missing.append(f"the privacy policy URL ({privacy})")

    # What Apple's reviewer needs: the owner's contact details, and a way to use the assistant.
    reply = attempt(call("GET", f"/v1/apps/{app}/betaAppReviewDetail"), "read the review details")
    review = (reply or {}).get("data", {}).get("attributes", {})
    if not all(review.get(k) for k in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")):
        missing.append("your name, phone and email under Beta App Review Information")
    if not review.get("notes"):
        missing.append("review notes saying how to try the assistant (Settings → Credits: buy a pack, free in the sandbox)")

    # The group, with its invitation link.
    reply = attempt(call("GET", f"/v1/apps/{app}/betaGroups", query={"limit": 50}), "list TestFlight groups")
    group = next((g for g in (reply or {}).get("data", []) if not g["attributes"].get("isInternalGroup") and g["attributes"].get("name") == GROUP_NAME), None)
    if not group and reply is not None:
        attributes = {"name": GROUP_NAME, "isInternalGroup": False, "feedbackEnabled": True}
        body = {"data": {"type": "betaGroups", "attributes": attributes, "relationships": {"app": {"data": {"type": "apps", "id": app}}}}}
        made = attempt(call("POST", "/v1/betaGroups", body), f"create the group “{GROUP_NAME}”")
        if made:
            group = made["data"]
            notice(f"Created the TestFlight group “{GROUP_NAME}” for invited testers.")
    if not group:
        finish()
        return

    # The build, once Apple has processed it.
    deadline = time.time() + 60 * int(os.environ.get("OSCURU_PROCESSING_MINUTES") or 60)
    build = None
    while True:
        status, reply = call("GET", "/v1/builds", query={"filter[app]": app, "filter[version]": str(build_number), "limit": 5})
        found = reply.get("data", []) if status < 300 else []
        state = found[0]["attributes"].get("processingState") if found else None
        if state == "VALID":
            build = found[0]
            break
        if state in ("FAILED", "INVALID") or time.time() > deadline:
            print(f"::warning::Build {build_number} was not processed ({state or 'not found'}); the next build will be shared instead.")
            finish()
            return
        time.sleep(30)

    if what_to_test:
        reply = attempt(call("GET", f"/v1/builds/{build['id']}/betaBuildLocalizations"), "read what to test")
        localizations = (reply or {}).get("data", [])
        if localizations:
            body = {"data": {"type": "betaBuildLocalizations", "id": localizations[0]["id"], "attributes": {"whatsNew": what_to_test}}}
            attempt(call("PATCH", f"/v1/betaBuildLocalizations/{localizations[0]['id']}", body), "write what to test")
        elif reply is not None:
            body = {"data": {"type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": what_to_test}, "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}}}}
            attempt(call("POST", "/v1/betaBuildLocalizations", body), "write what to test")

    added = attempt(call("POST", f"/v1/betaGroups/{group['id']}/relationships/builds", {"data": [{"type": "builds", "id": build["id"]}]}), "add the build to the group")
    if added is not None:
        print(f"Build {build_number} is in the group “{GROUP_NAME}”.")

    # The invitation link, letting in at most `limit` people.
    link = {"publicLinkEnabled": True, "publicLinkLimitEnabled": True, "publicLinkLimit": limit}
    if any(group["attributes"].get(k) != v for k, v in link.items()):
        changed = attempt(call("PATCH", f"/v1/betaGroups/{group['id']}", {"data": {"type": "betaGroups", "id": group["id"], "attributes": link}}), "turn on the invitation link")
        if changed:
            group = changed["data"]

    if added is not None and not missing:
        body = {"data": {"type": "betaAppReviewSubmissions", "relationships": {"build": {"data": {"type": "builds", "id": build["id"]}}}}}
        if attempt(call("POST", "/v1/betaAppReviewSubmissions", body), "send the build to beta review") is not None:
            print(f"Build {build_number} is sent to Apple's beta review.")
    elif missing:
        print(f"Build {build_number} is not sent to beta review until the details below are in App Store Connect.")
    if group["attributes"].get("publicLink"):
        notice(f"Invited testers join with {group['attributes']['publicLink']} (at most {limit} people), once Apple has approved a build.")
    finish()


# What the App Store shows, and what App Review and App Store Connect are told: the listing.
LISTING = os.path.join(os.path.dirname(os.path.abspath(__file__)), "app-store", "listing.json")
# App Store Connect's place for 6.9-inch iPhone screenshots (1320 × 2868) has kept the 6.7-inch name.
IPHONE_SCREENSHOTS = "APP_IPHONE_67"
# The App Store versions whose listing can still be changed.
EDITABLE = ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED", "INVALID_BINARY")
# The App Store versions that are out: the one on sale, and those it replaced.
RELEASED = ("READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_VERSION")


def listing(captures=None, check=False):
    """Makes App Store Connect say what scripts/app-store/listing.json says: the app's name,
    subtitle, privacy policy, category, age rating, content rights and server notifications; the
    version's text, URLs, screenshots (from `captures`, scripts/app-store/compose.js's output),
    review notes and build; the credit packs' names, review note and screenshot; a free price and
    every territory, if none are set. Changes only what differs, so it can run again. With `check`,
    changes nothing and says what it would change. What the API cannot do is said at the end."""
    with open(LISTING, encoding="utf-8") as handle:
        want = json.load(handle)
    app = app_id()
    changes, refused, missing = [], [], []

    def read(path, what, query=None):
        status, reply = call("GET", path, query=query)
        if status < 300:
            return reply
        if status != 404:
            refused.append(f"read {what} (HTTP {status}: {reason(reply)})")
        return None

    def every(path, what, query=None):
        """All of a list, page after page; None when App Store Connect will not say."""
        items, included = [], []
        while path:
            status, reply = call("GET", path, query=query)
            if status >= 300:
                if status != 404:
                    refused.append(f"read {what} (HTTP {status}: {reason(reply)})")
                return None, None
            items += reply.get("data", [])
            included += reply.get("included", [])
            following = reply.get("links", {}).get("next")
            path, query = (following.replace(API, ""), None) if following else (None, None)
        return items, included

    def absent(path, what):
        """True only when App Store Connect says there is none (not when it will not say)."""
        status, reply = call("GET", path)
        if status == 404:
            return True
        if status >= 300:
            refused.append(f"read {what} (HTTP {status}: {reason(reply)})")
        return False

    def show(what, value):
        if check:
            print(f"  now: {what}: {value}", flush=True)

    def write(method, path, body, what):
        changes.append(what)
        if check:
            return None
        status, reply = call(method, path, body)
        if status < 300:
            print(f"{what}: done", flush=True)
            return reply if reply is not None else {}
        refused.append(f"{what} (HTTP {status}: {reason(reply)})")
        return None

    def differing(current, wanted):
        return {k: v for k, v in wanted.items() if current.get(k) != v}

    def relation(kind, identifier):
        return {"data": {"type": kind, "id": identifier}}

    def upload(resource, path, relationships, what):
        """Reserves an asset, sends its bytes where App Store Connect says, and marks it uploaded."""
        with open(path, "rb") as handle:
            data = handle.read()
        made = write("POST", f"/v1/{resource}", {"data": {"type": resource, "attributes": {"fileName": os.path.basename(path), "fileSize": len(data)}, "relationships": relationships}}, what)
        if not made:
            return None
        asset = made["data"]
        for operation in asset["attributes"].get("uploadOperations") or []:
            chunk = data[operation["offset"]:operation["offset"] + operation["length"]]
            headers = {h["name"]: h["value"] for h in operation.get("requestHeaders") or []}
            with urllib.request.urlopen(urllib.request.Request(operation["url"], data=chunk, method=operation["method"], headers=headers), timeout=300) as response:
                response.read()
        done = {"data": {"type": resource, "id": asset["id"], "attributes": {"uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()}}}
        if write("PATCH", f"/v1/{resource}/{asset['id']}", done, f"{what}: uploaded") is None:
            return None
        # Apple processes the picture before it counts; a broken one says so here.
        for _ in range(60):
            status, reply = call("GET", f"/v1/{resource}/{asset['id']}")
            state = (reply.get("data", {}).get("attributes", {}).get("assetDeliveryState") or {}) if status < 300 else {}
            if state.get("state") == "COMPLETE":
                break
            if state.get("state") == "FAILED":
                refused.append(f"{what}: Apple could not process it ({'; '.join(e.get('description', '') for e in state.get('errors') or [])})")
                return None
            time.sleep(5)
        return asset["id"]

    def checksum(path):
        with open(path, "rb") as handle:
            return hashlib.md5(handle.read()).hexdigest()

    # A TestFlight upload can precede the App Store version. Check it even when the external
    # tester group could not be set up and the upload workflow never waited for processing.
    if check:
        query = {"filter[app]": app, "filter[preReleaseVersion.version]": want["version"],
                 "sort": "-uploadedDate", "limit": 1, "include": "buildBetaDetail"}
        builds = read("/v1/builds", "the latest TestFlight build", query)
        if builds is not None:
            latest = next(iter(builds["data"]), None)
            beta = next((item["attributes"] for item in builds.get("included", []) if item["type"] == "buildBetaDetails"), {})
            if latest:
                info = latest["attributes"]
                show("TestFlight", f"{want['version']} ({info['version']}) {info['processingState']}, "
                     f"internal {beta.get('internalBuildState', 'unknown')}, external {beta.get('externalBuildState', 'unknown')}")
            else:
                show("TestFlight", f"no build yet for {want['version']}")

    # The app: its content rights, and where Apple sends purchase and refund notifications (both
    # environments, version 2, as the server reads them).
    reply = read(f"/v1/apps/{app}", "the app")
    if reply:
        wanted = {
            "contentRightsDeclaration": want["contentRightsDeclaration"],
            "subscriptionStatusUrl": want["notificationsUrl"],
            "subscriptionStatusUrlVersion": "V2",
            "subscriptionStatusUrlForSandbox": want["notificationsUrl"],
            "subscriptionStatusUrlVersionForSandbox": "V2",
        }
        show("primary language", reply["data"]["attributes"].get("primaryLocale"))
        changed = differing(reply["data"]["attributes"], wanted)
        if changed:
            write("PATCH", f"/v1/apps/{app}", {"data": {"type": "apps", "id": app, "attributes": changed}}, "the app's " + ", ".join(changed))

    # The app information: category, name, subtitle and privacy policy in each language, age rating.
    reply = read(f"/v1/apps/{app}/appInfos", "the app information")
    infos = (reply or {}).get("data", [])
    info = next((i for i in infos if i["attributes"].get("state") in ("PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED")), infos[0] if infos else None)
    if info:
        reply = read(f"/v1/appInfos/{info['id']}/relationships/primaryCategory", "the category") or {}
        if (reply.get("data") or {}).get("id") != want["primaryCategory"]:
            body = {"data": {"type": "appInfos", "id": info["id"], "relationships": {"primaryCategory": relation("appCategories", want["primaryCategory"])}}}
            write("PATCH", f"/v1/appInfos/{info['id']}", body, f"the category ({want['primaryCategory']})")
        reply = read(f"/v1/appInfos/{info['id']}/appInfoLocalizations", "the app's names") or {}
        existing = {l["attributes"]["locale"]: l for l in reply.get("data", [])}
        show("app information languages", {k: v["attributes"].get("name") for k, v in existing.items()})
        for locale, text in want["locales"].items():
            wanted = {"name": text["name"], "subtitle": text["subtitle"], "privacyPolicyUrl": want["privacyPolicyUrl"]}
            if locale in existing:
                changed = differing(existing[locale]["attributes"], wanted)
                if changed:
                    body = {"data": {"type": "appInfoLocalizations", "id": existing[locale]["id"], "attributes": changed}}
                    write("PATCH", f"/v1/appInfoLocalizations/{existing[locale]['id']}", body, f"{locale}: " + ", ".join(changed))
            else:
                body = {"data": {"type": "appInfoLocalizations", "attributes": {"locale": locale, **wanted}, "relationships": {"appInfo": relation("appInfos", info["id"])}}}
                write("POST", "/v1/appInfoLocalizations", body, f"{locale}: name, subtitle and privacy policy")
        reply = read(f"/v1/appInfos/{info['id']}/ageRatingDeclaration", "the age rating")
        if reply:
            declaration = reply["data"]
            changed = differing(declaration["attributes"], want["ageRating"])
            if changed:
                body = {"data": {"type": "ageRatingDeclarations", "id": declaration["id"], "attributes": changed}}
                write("PATCH", f"/v1/ageRatingDeclarations/{declaration['id']}", body, f"the age rating ({len(changed)} answers)")
    elif reply is not None:
        missing.append("the app information (App Store Connect made none)")

    # The version, as the build says it: its text in each language, screenshots, review details and build.
    reply = read(f"/v1/apps/{app}/appStoreVersions", "the versions", {"filter[platform]": "IOS", "limit": 20}) or {}
    versions = reply.get("data", [])
    show("versions", [(v["attributes"].get("versionString"), v["attributes"].get("appVersionState")) for v in versions])
    version = next((v for v in versions if v["attributes"].get("appVersionState") in EDITABLE), None)
    # A version on its way out (with App Review, or approved and not yet released) is the only one
    # App Store Connect has room for.
    underway = next((v for v in versions if v["attributes"].get("appVersionState") not in EDITABLE + RELEASED), None)
    # What's new is said by updates only: App Store Connect takes none for the first version.
    update = any(v["attributes"].get("appVersionState") in RELEASED for v in versions)
    if version and version["attributes"].get("versionString") != want["version"]:
        body = {"data": {"type": "appStoreVersions", "id": version["id"], "attributes": {"versionString": want["version"]}}}
        write("PATCH", f"/v1/appStoreVersions/{version['id']}", body, f"the version number ({version['attributes'].get('versionString')} → {want['version']})")
    elif not version and underway:
        notice(
            f"Version {want['version']} waits for version {underway['attributes'].get('versionString')} "
            f"({underway['attributes'].get('appVersionState')}): App Store Connect takes a new version once that one is "
            "released or back from App Review. Run this again then.")
    elif not version:
        body = {"data": {"type": "appStoreVersions", "attributes": {"platform": "IOS", "versionString": want["version"]}, "relationships": {"app": relation("apps", app)}}}
        made = write("POST", "/v1/appStoreVersions", body, f"version {want['version']}")
        version = made["data"] if made else None
    if version:
        reply = read(f"/v1/appStoreVersions/{version['id']}/appStoreVersionLocalizations", "the version's text") or {}
        existing = {l["attributes"]["locale"]: l for l in reply.get("data", [])}
        show("version languages", list(existing))
        for locale, text in want["locales"].items():
            wanted = {k: text[k] for k in ("description", "keywords", "promotionalText")}
            wanted.update(supportUrl=want["supportUrl"], marketingUrl=want["marketingUrl"])
            if update:
                wanted["whatsNew"] = text["whatsNew"]
            localization = existing.get(locale)
            if localization:
                changed = differing(localization["attributes"], wanted)
                if changed:
                    body = {"data": {"type": "appStoreVersionLocalizations", "id": localization["id"], "attributes": changed}}
                    write("PATCH", f"/v1/appStoreVersionLocalizations/{localization['id']}", body, f"{locale}: " + ", ".join(changed))
            else:
                body = {"data": {"type": "appStoreVersionLocalizations", "attributes": {"locale": locale, **wanted}, "relationships": {"appStoreVersion": relation("appStoreVersions", version["id"])}}}
                made = write("POST", "/v1/appStoreVersionLocalizations", body, f"{locale}: the version's text")
                localization = made["data"] if made else None
            # Screenshots: replaced when they are not exactly the captured ones, in order.
            folder = os.path.join(captures, text["screenshots"]) if captures else None
            files = sorted(os.path.join(folder, f) for f in os.listdir(folder) if f.endswith(".png")) if folder and os.path.isdir(folder) else []
            if not files:
                missing.append(f"{locale}: screenshots (none given)")
            elif localization:
                reply = read(f"/v1/appStoreVersionLocalizations/{localization['id']}/appScreenshotSets", f"{locale}: screenshot sets") or {}
                screenshot_set = next((s for s in reply.get("data", []) if s["attributes"].get("screenshotDisplayType") == IPHONE_SCREENSHOTS), None)
                current = []
                if screenshot_set:
                    reply = read(f"/v1/appScreenshotSets/{screenshot_set['id']}/appScreenshots", f"{locale}: screenshots") or {}
                    current = reply.get("data", [])
                if [s["attributes"].get("sourceFileChecksum") for s in current] != [checksum(f) for f in files]:
                    if check:
                        changes.append(f"{locale}: {len(files)} screenshots in place of {len(current)}")
                    if not screenshot_set:
                        body = {"data": {"type": "appScreenshotSets", "attributes": {"screenshotDisplayType": IPHONE_SCREENSHOTS}, "relationships": {"appStoreVersionLocalization": relation("appStoreVersionLocalizations", localization["id"])}}}
                        made = write("POST", "/v1/appScreenshotSets", body, f"{locale}: a place for 6.9-inch screenshots")
                        screenshot_set = made["data"] if made else None
                    for old in current:
                        write("DELETE", f"/v1/appScreenshots/{old['id']}", None, f"{locale}: remove screenshot {old['attributes'].get('fileName')}")
                    if screenshot_set:
                        uploaded = [upload("appScreenshots", f, {"appScreenshotSet": relation("appScreenshotSets", screenshot_set["id"])}, f"{locale}: screenshot {os.path.basename(f)}") for f in files]
                        if all(i is not None for i in uploaded):
                            body = {"data": [{"type": "appScreenshots", "id": i} for i in uploaded]}
                            write("PATCH", f"/v1/appScreenshotSets/{screenshot_set['id']}/relationships/appScreenshots", body, f"{locale}: screenshots in order")

        # What App Review is told; the contact's name and phone are the owner's to give.
        reply = read(f"/v1/appStoreVersions/{version['id']}/appStoreReviewDetail", "the review details")
        wanted = {"notes": want["review"]["notes"], "contactEmail": want["review"]["contactEmail"], "demoAccountRequired": False}
        detail = (reply or {}).get("data")
        # App Store Connect keeps no review details without a contact, so they wait for the owner's.
        attributes = (detail or {}).get("attributes", {})
        if attributes.get("contactFirstName") and attributes.get("contactLastName") and attributes.get("contactPhone"):
            changed = differing(attributes, wanted)
            if changed:
                write("PATCH", f"/v1/appStoreReviewDetails/{detail['id']}", {"data": {"type": "appStoreReviewDetails", "id": detail["id"], "attributes": changed}}, "review details: " + ", ".join(changed))
        else:
            missing.append("App Review's contact name and phone (the version's App Review Information); the review notes follow on the next run")
        if version["attributes"].get("copyright") != want["copyright"]:
            body = {"data": {"type": "appStoreVersions", "id": version["id"], "attributes": {"copyright": want["copyright"]}}}
            write("PATCH", f"/v1/appStoreVersions/{version['id']}", body, f"the copyright line ({want['copyright']})")

        # The newest processed build of this version number.
        reply = read("/v1/builds", "the builds", {"filter[app]": app, "filter[preReleaseVersion.version]": want["version"], "filter[processingState]": "VALID", "sort": "-uploadedDate", "limit": 1}) or {}
        build = (reply.get("data") or [None])[0]
        if build:
            reply = read(f"/v1/appStoreVersions/{version['id']}/relationships/build", "the version's build") or {}
            if (reply.get("data") or {}).get("id") != build["id"]:
                write("PATCH", f"/v1/appStoreVersions/{version['id']}/relationships/build", relation("builds", build["id"]), f"build {build['attributes'].get('version')} for version {want['version']}")
        else:
            missing.append(f"a processed build of version {want['version']} (the next TestFlight build is one)")

    def pack_territories(purchases):
        """The territories the first pack with an availability is sold in, else every territory."""
        for other in purchases:
            reply = read(f"/v2/inAppPurchases/{other['id']}/inAppPurchaseAvailability", "a pack's territories")
            if reply and reply.get("data"):
                listed = read(f"/v1/inAppPurchaseAvailabilities/{reply['data']['id']}/availableTerritories", "a pack's territories", {"limit": 200}) or {}
                if listed.get("data"):
                    return [t["id"] for t in listed["data"]]
        return [t["id"] for t in (read("/v1/territories", "the territories", {"limit": 200}) or {}).get("data", [])]

    # The credit packs: their review note, names in each language, review screenshot and territories.
    packs = want["inAppPurchases"]
    reply = read(f"/v1/apps/{app}/inAppPurchasesV2", "the in-app purchases", {"limit": 50}) or {}
    found = {p["attributes"].get("productId"): p for p in reply.get("data", [])}
    screenshot = os.path.join(captures, packs["reviewScreenshot"]) if captures else None
    for product, texts in packs["products"].items():
        purchase = found.get(product)
        if not purchase:
            missing.append(f"the in-app purchase {product} (create it in App Store Connect)")
            continue
        if purchase["attributes"].get("reviewNote") != packs["reviewNote"]:
            body = {"data": {"type": "inAppPurchases", "id": purchase["id"], "attributes": {"reviewNote": packs["reviewNote"]}}}
            write("PATCH", f"/v2/inAppPurchases/{purchase['id']}", body, f"{product}: review note")
        reply = read(f"/v2/inAppPurchases/{purchase['id']}/inAppPurchaseLocalizations", f"{product}: names") or {}
        existing = {l["attributes"]["locale"]: l for l in reply.get("data", [])}
        show(f"{product} languages", {k: (v["attributes"].get("name"), v["attributes"].get("description")) for k, v in existing.items()})
        for locale, text in texts.items():
            if locale in existing:
                changed = differing(existing[locale]["attributes"], text)
                if changed:
                    body = {"data": {"type": "inAppPurchaseLocalizations", "id": existing[locale]["id"], "attributes": changed}}
                    write("PATCH", f"/v1/inAppPurchaseLocalizations/{existing[locale]['id']}", body, f"{product} {locale}: " + ", ".join(changed))
            else:
                body = {"data": {"type": "inAppPurchaseLocalizations", "attributes": {"locale": locale, **text}, "relationships": {"inAppPurchaseV2": relation("inAppPurchases", purchase["id"])}}}
                write("POST", "/v1/inAppPurchaseLocalizations", body, f"{product} {locale}: name and description")
        if screenshot and os.path.exists(screenshot):
            reply = read(f"/v2/inAppPurchases/{purchase['id']}/appStoreReviewScreenshot", f"{product}: review screenshot")
            current = (reply or {}).get("data")
            if not current or current["attributes"].get("sourceFileChecksum") != checksum(screenshot):
                if current:
                    write("DELETE", f"/v1/inAppPurchaseAppStoreReviewScreenshots/{current['id']}", None, f"{product}: remove the old review screenshot")
                upload("inAppPurchaseAppStoreReviewScreenshots", screenshot, {"inAppPurchaseV2": relation("inAppPurchases", purchase["id"])}, f"{product}: review screenshot")
        else:
            missing.append(f"{product}: the review screenshot (none given)")
        # Where it is sold: as the other packs are, or everywhere if none is set.
        if absent(f"/v2/inAppPurchases/{purchase['id']}/inAppPurchaseAvailability", f"{product}: where it is sold"):
            territories = pack_territories(found.values())
            if territories:
                body = {"data": {"type": "inAppPurchaseAvailabilities", "attributes": {"availableInNewTerritories": True}, "relationships": {
                    "inAppPurchase": relation("inAppPurchases", purchase["id"]),
                    "availableTerritories": {"data": [{"type": "territories", "id": t} for t in territories]}}}}
                write("POST", "/v1/inAppPurchaseAvailabilities", body, f"{product}: sold in {len(territories)} territories")
        state = purchase["attributes"].get("state")
        if state not in ("READY_TO_SUBMIT", "WAITING_FOR_REVIEW", "IN_REVIEW", "APPROVED"):
            print(f"{product} was {state} before this run.")
            if absent(f"/v2/inAppPurchases/{purchase['id']}/iapPriceSchedule", f"{product}: its price"):
                missing.append(f"{product}: a price (the pack's page in App Store Connect)")

    # A free price, when the app has none (a schedule with no price counts as none).
    status, reply = call("GET", f"/v1/apps/{app}/appPriceSchedule")
    if status < 300 or status == 404:
        prices = []
        if status < 300:
            prices, _ = every(f"/v1/appPriceSchedules/{reply['data']['id']}/manualPrices", "the price")
        if prices is not None and not prices:
            points, _ = every(f"/v1/apps/{app}/appPricePoints", "the price points", {"filter[territory]": "USA", "limit": 200})
            free = next((p for p in points or [] if float(p["attributes"].get("customerPrice") or 1) == 0), None)
            if free:
                body = {
                    "data": {"type": "appPriceSchedules", "relationships": {
                        "app": relation("apps", app), "baseTerritory": relation("territories", "USA"),
                        "manualPrices": {"data": [{"type": "appPrices", "id": "${free}"}]}}},
                    "included": [{"type": "appPrices", "id": "${free}", "attributes": {"startDate": None}, "relationships": {"appPricePoint": relation("appPricePoints", free["id"])}}],
                }
                write("POST", "/v1/appPriceSchedules", body, "a free price")
    else:
        refused.append(f"read the price (HTTP {status}: {reason(reply)})")

    # Where the app is sold: every territory but those listing.json leaves out.
    unavailable = set(want.get("unavailableTerritories", []))
    status, reply = call("GET", f"/v1/apps/{app}/appAvailabilityV2")
    if status == 404:
        territories = [t["id"] for t in (every("/v1/territories", "the territories", {"limit": 200})[0] or [])]
        if territories:
            body = {
                "data": {"type": "appAvailabilities", "attributes": {"availableInNewTerritories": True}, "relationships": {
                    "app": relation("apps", app),
                    "territoryAvailabilities": {"data": [{"type": "territoryAvailabilities", "id": f"${{{t}}}"} for t in territories]}}},
                "included": [{"type": "territoryAvailabilities", "id": f"${{{t}}}", "attributes": {"available": t not in unavailable, "releaseDate": None, "preOrderEnabled": False}, "relationships": {"territory": relation("territories", t)}} for t in territories],
            }
            write("POST", "/v2/appAvailabilities", body, f"sold in {len(territories) - len(unavailable)} territories")
    elif status < 300:
        availabilities, _ = every(f"/v2/appAvailabilities/{reply['data']['id']}/territoryAvailabilities", "where the app is sold", {"include": "territory", "limit": 200})
        for availability in availabilities or []:
            territory = ((availability.get("relationships") or {}).get("territory") or {}).get("data", {}).get("id")
            if territory in unavailable and availability["attributes"].get("available"):
                body = {"data": {"type": "territoryAvailabilities", "id": availability["id"], "attributes": {"available": False}}}
                write("PATCH", f"/v1/territoryAvailabilities/{availability['id']}", body, f"not sold in {territory}")
    else:
        refused.append(f"read where the app is sold (HTTP {status}: {reason(reply)})")

    print(("Would change" if check else "Changed") + f" {len(changes)} things." + ("" if not check else "\n  " + "\n  ".join(changes)))
    if refused:
        print("::warning::App Store Connect refused: " + "; ".join(refused) + ". The key needs the App Manager or Admin role.")
    missing.append(
        "App Privacy (the data types in docs/app-store.md) and the EU trader status (Business > Agreements > Compliance), "
        "unless they are done: the API can see neither")
    notice("Still for you in App Store Connect: " + "; ".join(missing) + ".")
    if refused:
        sys.exit(1)


def submit(check=False):
    """Sends the App Store version waiting to be submitted to App Review, together with the in-app
    purchases ready to go with it (the first ones must go with a version): one review submission
    holding the version and each pack's own version. A submission App Review turned back (with
    unresolved issues) takes nothing more: it is sent again as it is, its rejected items marked
    resolved, once it holds the version and the packs. With `check`, only says whether it can."""
    app = app_id()

    def refused(what, reply):
        """Apple's own words for a refusal, with the errors it attaches to it."""
        details = []
        for error in reply.get("errors", []):
            details.append(error.get("detail") or error.get("title", ""))
            for related in (error.get("meta") or {}).get("associatedErrors", {}).values():
                details += [f"  {e.get('code', '')}: {e.get('detail') or e.get('title', '')}" for e in related]
        sys.exit(f"App Store Connect refused to {what}:\n" + "\n".join(details or [json.dumps(reply)[:2000]]))

    def must(result, what):
        status, reply = result
        if status >= 300:
            refused(f"{what} (HTTP {status})", reply)
        return reply

    reply = must(call("GET", f"/v1/apps/{app}/appStoreVersions", query={"filter[platform]": "IOS", "limit": 20}), "read the versions")
    version = next((v for v in reply["data"] if v["attributes"].get("appVersionState") in EDITABLE), None)
    if not version:
        states = ", ".join(f"{v['attributes'].get('versionString')} {v['attributes'].get('appVersionState')}" for v in reply["data"])
        if check:
            # The answer a check is for, when a version is with App Review: not a failure.
            print(f"No version is waiting to be submitted: {states}.")
            return
        sys.exit(f"No version is waiting to be submitted: {states}")
    name = version["attributes"].get("versionString")
    purchases = must(call("GET", f"/v1/apps/{app}/inAppPurchasesV2", query={"limit": 50}), "read the in-app purchases").get("data", [])
    for purchase in purchases:
        print(f"{purchase['attributes'].get('productId')}: {purchase['attributes'].get('state')}")
    blocked = [p["attributes"].get("productId") for p in purchases if p["attributes"].get("state") in ("MISSING_METADATA", "DEVELOPER_ACTION_NEEDED", "REJECTED")]
    if blocked:
        sys.exit(f"Not submitting: {', '.join(blocked)} cannot go to review yet (asc.py listing --check says what each lacks).")
    ready = [p for p in purchases if p["attributes"].get("state") == "READY_TO_SUBMIT"]

    def versions_of(purchase):
        product = purchase["attributes"].get("productId")
        return must(call("GET", f"/v2/inAppPurchases/{purchase['id']}/versions", query={"limit": 20}), f"read {product}'s versions").get("data", [])

    reply = must(call("GET", "/v1/reviewSubmissions", query={"filter[app]": app, "filter[platform]": "IOS", "filter[state]": "UNRESOLVED_ISSUES"}), "read the review submission App Review turned back")
    returned = (reply.get("data") or [None])[0]
    if returned:
        items = must(call("GET", f"/v1/reviewSubmissions/{returned['id']}/items", query={"include": "appStoreVersion,inAppPurchaseVersion", "limit": 50}), "read what the turned back review submission holds").get("data", [])
        held = {}
        for item in items:
            kind, linked = next(((k, v["data"]) for k, v in (item.get("relationships") or {}).items() if (v or {}).get("data")), ("item", {}))
            print(f"Turned back by App Review: {kind} {item['attributes'].get('state')}")
            if item["attributes"].get("state") != "REMOVED":
                held[linked.get("id")] = item
        missing = [] if version["id"] in held else [f"version {name}"]
        missing += [p["attributes"].get("productId") for p in ready if not any(v["id"] in held for v in versions_of(p))]
        if missing:
            sys.exit(f"The submission App Review turned back takes nothing more, and lacks {', '.join(missing)}: "
                     "in App Store Connect, take its rejected items out (App Review, the submission), then run this again.")
        if check:
            print(f"Ready to send version {name} to App Review again, with {len(ready)} in-app purchases, in the submission App Review turned back.")
            return
        for item in held.values():
            if item["attributes"].get("state") == "REJECTED":
                body = {"data": {"type": "reviewSubmissionItems", "id": item["id"], "attributes": {"resolved": True}}}
                must(call("PATCH", f"/v1/reviewSubmissionItems/{item['id']}", body), "mark a rejected item resolved")
                print("A rejected item is marked resolved.")
        body = {"data": {"type": "reviewSubmissions", "id": returned["id"], "attributes": {"submitted": True}}}
        must(call("PATCH", f"/v1/reviewSubmissions/{returned['id']}", body), f"send version {name} to App Review again")
        notice(f"Version {name} is with App Review again, with {len(ready)} in-app purchases. App Store Connect shows its progress.")
        return
    if check:
        print(f"Ready to send version {name} to App Review, with {len(ready)} in-app purchases.")
        return

    # Each pack goes to review as its version waiting to be submitted (made if it has none).
    pack_versions = []
    for purchase in ready:
        product = purchase["attributes"].get("productId")
        waiting = next((v for v in versions_of(purchase) if v["attributes"].get("state") in ("PREPARE_FOR_SUBMISSION", "READY_FOR_REVIEW")), None)
        if not waiting:
            body = {"data": {"type": "inAppPurchaseVersions", "relationships": {"inAppPurchase": {"data": {"type": "inAppPurchases", "id": purchase["id"]}}}}}
            waiting = must(call("POST", "/v1/inAppPurchaseVersions", body), f"start a version of {product}")["data"]
        pack_versions.append((product, waiting["id"]))

    reply = must(call("GET", "/v1/reviewSubmissions", query={"filter[app]": app, "filter[platform]": "IOS", "filter[state]": "READY_FOR_REVIEW"}), "read open review submissions")
    if reply.get("data"):
        submission = reply["data"][0]
    else:
        body = {"data": {"type": "reviewSubmissions", "attributes": {"platform": "IOS"}, "relationships": {"app": {"data": {"type": "apps", "id": app}}}}}
        submission = must(call("POST", "/v1/reviewSubmissions", body), "start a review submission")["data"]

    def add(kind, identifier, what):
        body = {"data": {"type": "reviewSubmissionItems", "relationships": {
            "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": submission["id"]}},
            kind: {"data": {"type": kind + "s", "id": identifier}}}}}
        status, reply = call("POST", "/v1/reviewSubmissionItems", body)
        if status >= 300 and not any("already" in (e.get("detail") or "").lower() for e in reply.get("errors", [])):
            refused(f"add {what} to the review submission (HTTP {status})", reply)
        print(f"{what} is in the review submission.")

    add("appStoreVersion", version["id"], f"version {name}")
    for product, identifier in pack_versions:
        add("inAppPurchaseVersion", identifier, product)
    body = {"data": {"type": "reviewSubmissions", "id": submission["id"], "attributes": {"submitted": True}}}
    must(call("PATCH", f"/v1/reviewSubmissions/{submission['id']}", body), f"send version {name} to App Review")
    notice(f"Version {name} is with App Review, with {len(pack_versions)} in-app purchases. App Store Connect shows its progress.")


# What Cloudflare adds when it sells the credit that pays for the model (AI Gateway's Unified Billing).
CLOUDFLARE_FEE = 0.05
# US dollar exchange rates for every currency, to put Apple's proceeds beside the model use they pay for.
DOLLAR_RATES = "https://open.er-api.com/v6/latest/USD"


def prices():
    """What each credit pack sells for and brings in, in every territory it is sold in: the customer's
    price and Apple's proceeds (what is left after the VAT or sales tax Apple pays and its commission),
    as App Store Connect works them out, beside the model use the pack gives (a hundred credits to the
    dollar, and Cloudflare's fee on top). Reads only."""
    app = app_id()
    with urllib.request.urlopen(DOLLAR_RATES, timeout=60) as response:
        rates = json.load(response)["rates"]
    today = time.strftime("%Y-%m-%d")
    purchases = ok(*call("GET", f"/v1/apps/{app}/inAppPurchasesV2", query={"limit": 50}), "read the in-app purchases")["data"]
    for purchase in sorted(purchases, key=lambda p: int(p["attributes"]["productId"].rsplit(".", 1)[1])):
        product = purchase["attributes"]["productId"]
        credits = int(product.rsplit(".", 1)[1])
        cost = credits / 100 * (1 + CLOUDFLARE_FEE)
        schedule = ok(*call("GET", f"/v2/inAppPurchases/{purchase['id']}/iapPriceSchedule"), f"read {product}'s price schedule")["data"]["id"]
        rows = []
        for kind in ("manualPrices", "automaticPrices"):
            path = f"/v1/inAppPurchasePriceSchedules/{schedule}/{kind}"
            query = {"include": "inAppPurchasePricePoint,territory", "limit": 200}
            while path:
                reply = ok(*call("GET", path, query=query), f"read {product}'s prices")
                included = {(i["type"], i["id"]): i for i in reply.get("included", [])}
                for price in reply["data"]:
                    dates = price["attributes"]
                    if (dates.get("startDate") or today) > today or (dates.get("endDate") or "9999") <= today:
                        continue
                    point = included[("inAppPurchasePricePoints", price["relationships"]["inAppPurchasePricePoint"]["data"]["id"])]["attributes"]
                    territory = included[("territories", price["relationships"]["territory"]["data"]["id"])]
                    currency = territory["attributes"]["currency"]
                    customer, proceeds = float(point["customerPrice"]), float(point["proceeds"])
                    dollars = proceeds / rates[currency] if currency in rates else None
                    rows.append((territory["id"], currency, customer, proceeds, dollars))
                following = reply.get("links", {}).get("next")
                path, query = (following.replace(API, ""), None) if following else (None, None)
        print(f"\n{product}: {credits} credits, ${credits / 100:.2f} of model use, ${cost:.2f} with Cloudflare's fee.")
        print("  territory  price          proceeds       kept   in dollars  left")
        priced = sorted((r for r in rows if r[4] is not None), key=lambda r: r[4])
        for territory, currency, customer, proceeds, dollars in priced:
            print(f"  {territory:<9}  {customer:>9.2f} {currency}  {proceeds:>9.2f} {currency}  {proceeds / customer:>4.0%}  {dollars:>10.2f}  {dollars - cost:>5.2f}")
        for territory, currency, customer, proceeds, _ in (r for r in rows if r[4] is None):
            print(f"  {territory:<9}  {customer:>9.2f} {currency}  {proceeds:>9.2f} {currency}  (no dollar rate)")
        if priced:
            left = [r[4] - cost for r in priced]
            losing = [r[0] for r in priced if r[4] < cost]
            print(
                f"  Left after the model use, in {len(priced)} territories: from ${left[0]:.2f} ({priced[0][0]}) to ${left[-1]:.2f} "
                f"({priced[-1][0]}), half above ${left[len(left) // 2]:.2f}. Below the cost of its model use: {', '.join(losing) or 'none'}.")


@cache
def swift_sources():
    return {p.stem for p in (Path(__file__).resolve().parents[1] / "ios").rglob("*.swift")
            if p.stem.isidentifier() and not p.stem.startswith("_")}


def crash_frames(text):
    """Keep the exception and faulting stack locations. No paths, comments or untrusted symbols."""
    known = (
        "abort", "objc_exception_throw", "objc_release", "swift_release", "swift_retain", "swift_abortRetainUnowned",
        "swift_unexpectedError", "swift_task_reportUnexpectedExecutor", "swift_dynamicCastFailure",
        "swift_beginAccess", "swift_endAccess", "swift_abort", "swift_reportError", "swift_deallocClassInstance",
        "swift_isUniquelyReferenced", "dispatch_assert_queue", "dispatch_sync", "dispatch_semaphore",
        "pthread_kill", "pthread_mutex", "malloc", "free", "cxa_throw", "terminate", "fatalError",
        "NSException", "NSAssertionHandler", "NSInvalidArgumentException", "MTLCommandBuffer",
        "CIContext", "CIFilter", "CIRAWFilter", "CIImage", "CI::", "AGX", "Metal", "CoreImage", "CoreFoundation",
        "CoreGraphics", "ImageIO", "UIKitCore", "Foundation", "libswiftCore", "libdispatch", "libsystem",
        "wgpu", "Rust", "Oscuru", "Benchmark", "SpeedTest", "RawSpeed", "Diagnostics",
        "__assert_rtn", "os_unfair_lock", "abort_with_payload", "malloc_zone", "tiny_malloc",
        "CGBitmapContext", "CGContext", "CIKernel", "CIRender", "CIFormat", "IOSurface",
        "render", "toBitmap", "RenderTask", "texture", "Texture", "MTL", "allocation", "checkMemory",
        "bad_alloc", "CppException", "commandBuffer", "createImage", "kprintf",
    )
    traces = []
    for section in re.split(r"(?m)^(?:Last Exception Backtrace|Thread \d+ Crashed[^:\n]*):[ \t]*\r?\n", text)[1:]:
        frames = []
        for line in section.splitlines()[:32]:
            if not re.match(r"^\s*\d+\s+", line):
                break
            locations = [f"{file}.swift:{number}" for file, number in re.findall(r"(\w+)\.swift:(\d{1,6})", line)
                         if file in swift_sources()]
            matches = [term for term in known if term in line]
            frames.append("/".join(dict.fromkeys(locations + matches)) or "?")
        if frames:
            traces.append(" > ".join(frames))
    return traces


def crash_summary(build, text):
    """Only fixed diagnostic terms can reach a public workflow. Never echo log lines or feedback."""
    markers = (
        "EXC_BAD_ACCESS", "EXC_BREAKPOINT", "EXC_CRASH", "EXC_RESOURCE", "SIGABRT", "SIGKILL",
        "SIGSEGV", "SIGTRAP", "Jetsam", "highwater", "per-process-limit", "out of memory",
        "0x8badf00d", "watchdog", "MTLCommandBufferError", "Metal", "CoreImage", "ImageIO",
        "wgpu", "RawSpeed", "SpeedTest", "Benchmark", "Diagnostics", "SwiftUI", "libswiftCore",
    )
    number = str(build)
    if not number.isascii() or not number.isdecimal() or len(number) > 10:
        number = "unknown"
    lower = text.lower()
    found = [term for term in markers if term.lower() in lower]
    summary = f"Build {number}, log mentions " + (", ".join(found) or "no known markers")
    return "\n".join([summary] + crash_frames(text))


def crashes(out):
    """Reads TestFlight crash reports. Keep raw crash logs and metadata out of Actions artifacts."""
    public_run = os.environ.get("GITHUB_ACTIONS") == "true"
    os.makedirs(out, exist_ok=True)
    reply = ok(*call("GET", "/v1/apps", query={"filter[bundleId]": BUNDLE_ID}), "look up the app")
    apps = [a for a in reply["data"] if a["attributes"]["bundleId"] == BUNDLE_ID]
    if not apps:
        sys.exit("No App Store Connect app for " + BUNDLE_ID)
    app = apps[0]["id"]
    submissions = []
    path, query = f"/v1/apps/{app}/betaFeedbackCrashSubmissions", {"limit": 200, "include": "build"}
    while path:
        status, reply = call("GET", path, query=query)
        if status >= 300 and query and "include" in query:
            # Not every version of the API takes "include" here.
            query = {"limit": 200}
            continue
        reply = ok(status, reply, "list the crash reports")
        submissions += reply.get("data", [])
        builds = {b["id"]: b["attributes"].get("version") for b in reply.get("included", []) if b.get("type") == "builds"}
        for submission in reply.get("data", []):
            build = submission.get("relationships", {}).get("build", {}).get("data") or {}
            submission["buildNumber"] = builds.get(build.get("id"))
        following = reply.get("links", {}).get("next")
        path, query = (following.replace(API, ""), None) if following else (None, None)
    print(f"{len(submissions)} crash reports.")
    summary = []
    for index, submission in enumerate(sorted(submissions, key=lambda s: s["attributes"].get("createdDate") or "", reverse=True)):
        attributes = {k: v for k, v in submission["attributes"].items() if k not in ("email", "testerEmail")}
        status, log = call("GET", f"/v1/betaFeedbackCrashSubmissions/{submission['id']}/crashLog")
        text = ""
        if status < 300:
            data = log.get("data", {}).get("attributes", {})
            # The log's text, under whichever attribute holds it.
            text = data.get("logText") or next((v for v in data.values() if isinstance(v, str) and len(v) > 200), "") or json.dumps(data, indent=2)
        else:
            text = f"(no crash log: HTTP {status}: {reason(log)})"
        if public_run:
            summary.append(crash_summary(submission.get("buildNumber"), text if status < 300 else ""))
            continue
        name = f"{index + 1:02d}-build{submission.get('buildNumber') or 'unknown'}"
        with open(os.path.join(out, name + ".crash"), "w") as handle:
            handle.write(text)
        with open(os.path.join(out, name + ".json"), "w") as handle:
            json.dump({"id": submission["id"], "build": submission.get("buildNumber"), **attributes}, handle, indent=2)
        summary.append(f"{name}: {attributes.get('createdDate')} build {submission.get('buildNumber')} {attributes.get('deviceModel')} iOS {attributes.get('osVersion')}")
    with open(os.path.join(out, "summary.txt"), "w") as handle:
        handle.write("\n".join(summary) + "\n")
    print("\n".join(summary))


def internal_build():
    """Both TestFlight jobs check out the requested commit before running this script."""
    audience = subprocess.check_output(
        ["git", "log", "-1", "--format=%(trailers:key=TestFlight,valueonly)"],
        cwd=os.path.dirname(os.path.abspath(__file__)), text=True,
    )
    return "internal" in audience.lower().splitlines()


if __name__ == "__main__":
    if sys.argv[1] in ("testers", "share") and internal_build():
        notice("Internal TestFlight build. Keeping the current testers and skipping external distribution and beta review.")
        sys.exit(0)
    if sys.argv[1] == "prepare":
        prepare(sys.argv[2], sys.argv[3])
    elif sys.argv[1] == "testers":
        testers(sys.argv[2])
    elif sys.argv[1] == "share":
        text = None
        if len(sys.argv) > 3 and os.path.exists(sys.argv[3]):
            with open(sys.argv[3]) as handle:
                text = handle.read().strip()[:3900] or None
        share(sys.argv[2], text)
    elif sys.argv[1] == "crashes":
        crashes(sys.argv[2])
    elif sys.argv[1] == "submit":
        submit(check="--check" in sys.argv[2:])
    elif sys.argv[1] == "prices":
        prices()
    elif sys.argv[1] == "listing":
        arguments = [a for a in sys.argv[2:] if a != "--check"]
        listing(arguments[0] if arguments else None, check="--check" in sys.argv[2:])
    else:
        sys.exit(__doc__)
