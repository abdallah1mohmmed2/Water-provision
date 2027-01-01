#!/usr/bin/env python3
"""Load one registered Android flavor's public Firebase config into CI env."""
from __future__ import annotations

import json
import os
from pathlib import Path

PRIMARY_PACKAGE = "com.saqia.saqia_station"
CLONE_PACKAGE = "com.saqia.saqia_station.clone"
CONFIG_PATH = Path("android/app/google-services.json")
CLONE_CONFIG_PATH = Path("android/app/src/clone/google-services.json")
EXPECTED_PACKAGE = PRIMARY_PACKAGE
PILOT_BRANCH = "feature/firebase-station-foundation"
PILOT_PROJECT_ID = "manzoma-ststion"


def config_path_for_flavor(flavor: str) -> Path:
    if flavor == "primary":
        return CONFIG_PATH
    if flavor == "clone":
        return CLONE_CONFIG_PATH
    raise SystemExit(f"Unsupported Android flavor: {flavor!r}; use primary or clone.")


def extract_firebase_values(config: dict, flavor: str) -> dict[str, str]:
    expected_package = {
        "primary": PRIMARY_PACKAGE,
        "clone": CLONE_PACKAGE,
    }.get(flavor)
    if expected_package is None:
        raise SystemExit(f"Unsupported Android flavor: {flavor!r}; use primary or clone.")

    project = config.get("project_info") or {}
    project_id = str(project.get("project_id") or "").strip()
    sender_id = str(project.get("project_number") or "").strip()
    clients = config.get("client") or []
    matching = [
        client for client in clients
        if (
            (client.get("client_info") or {})
            .get("android_client_info", {})
            .get("package_name")
            == expected_package
        )
    ]

    if not project_id or not sender_id:
        raise SystemExit("Firebase project_id/project_number is missing.")
    if project_id != PILOT_PROJECT_ID:
        raise SystemExit(
            f"Android flavor {flavor} must target {PILOT_PROJECT_ID}, not {project_id}."
        )
    if len(matching) != 1:
        raise SystemExit(
            f"Expected exactly one Firebase Android client for {expected_package}; "
            f"found {len(matching)}. Register this package in Firebase and use its "
            "downloaded google-services.json."
        )

    client = matching[0]
    app_id = str(
        (client.get("client_info") or {}).get("mobilesdk_app_id") or ""
    ).strip()
    api_keys = client.get("api_key") or []
    api_key = str((api_keys[0] if api_keys else {}).get("current_key") or "").strip()
    storage_bucket = str(project.get("storage_bucket") or "").strip()

    if not app_id or not api_key:
        raise SystemExit("Firebase mobilesdk_app_id/api_key is missing.")

    return {
        "SAQIA_FIREBASE_API_KEY": api_key,
        "SAQIA_FIREBASE_APP_ID": app_id,
        "SAQIA_FIREBASE_MESSAGING_SENDER_ID": sender_id,
        "SAQIA_FIREBASE_PROJECT_ID": project_id,
        "SAQIA_FIREBASE_STORAGE_BUCKET": storage_bucket,
    }


def main() -> None:
    flavor = os.environ.get("SAQIA_ANDROID_FLAVOR", "primary").strip()
    config_path = config_path_for_flavor(flavor)
    if not config_path.is_file():
        raise SystemExit(
            f"Missing Firebase config for Android flavor {flavor}: {config_path}. "
            "Register the package in the existing Firebase project, download its "
            "google-services.json, and save it at this path."
        )

    try:
        config = json.loads(config_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise SystemExit(f"Invalid Firebase config JSON at {config_path}: {error}") from error

    values = extract_firebase_values(config, flavor)
    current_branch = os.environ.get("GITHUB_HEAD_REF") or os.environ.get(
        "GITHUB_REF_NAME", ""
    )
    if current_branch == PILOT_BRANCH and values["SAQIA_FIREBASE_PROJECT_ID"] != PILOT_PROJECT_ID:
        raise SystemExit(
            f"{PILOT_BRANCH} must target {PILOT_PROJECT_ID}, "
            f"not {values['SAQIA_FIREBASE_PROJECT_ID']}."
        )

    github_env = os.environ.get("GITHUB_ENV")
    if github_env:
        with open(github_env, "a", encoding="utf-8") as output:
            for key, value in values.items():
                output.write(f"{key}={value}\n")
    else:
        for key, value in values.items():
            print(f"--dart-define={key}={value}")


if __name__ == "__main__":
    main()
