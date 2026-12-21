"""Writes medallion's configuration and data, from the OASIS example bundles.

Usage: seed.py BUNDLES_DIRECTORY OUTPUT_DIRECTORY
"""

import json
import pathlib
import sys

bundles, output = map(pathlib.Path, sys.argv[1:])
MEDIA_TYPE = "application/stix+json;version=2.1"

objects = {}
for path in sorted(bundles.glob("*.json")):
    for item in json.loads(path.read_text())["objects"]:
        objects.setdefault(item["id"], item)

# One millisecond apart, so that every object has its own date_added.
manifest = [
    {
        "id": item["id"],
        "date_added": f"2026-01-01T00:00:00.{index:03}000Z",
        "version": item.get("modified", item["created"]),
        "media_type": MEDIA_TYPE,
    }
    for index, item in enumerate(objects.values())
]

status = {
    "id": "2d086da7-4bdc-4f91-900e-d77486753710",
    "status": "complete",
    # Medallion deletes old statuses.
    "request_timestamp": "2099-01-01T00:00:00.000000Z",
    "total_count": 1,
    "success_count": 1,
    "successes": [{"id": manifest[0]["id"], "version": manifest[0]["version"]}],
    "failure_count": 0,
    "pending_count": 0,
}

data = {
    "/discovery": {
        "title": "Medallion",
        "default": "/api1/",
        "api_roots": ["/api1/", "/api2/"],
    },
    "api1": {
        "information": {
            "title": "OASIS examples",
            "versions": ["application/taxii+json;version=2.1"],
            "max_content_length": 9765625,
        },
        "status": [status],
        "collections": [
            {
                "id": "91a7b528-80eb-42ed-a74d-c6fbd5a26116",
                "title": "Example bundles",
                "can_read": True,
                "can_write": False,
                "media_types": [MEDIA_TYPE],
                "objects": list(objects.values()),
                "manifest": manifest,
            },
            {
                "id": "64993447-4d7e-4f70-b94d-d7f33742ee63",
                "title": "Secret",
                "can_read": False,
                "can_write": False,
                "media_types": [MEDIA_TYPE],
            },
        ],
    },
    # Tests add objects here and delete them again.
    "api2": {
        "information": {
            "title": "Writable",
            "versions": ["application/taxii+json;version=2.1"],
            "max_content_length": 9765625,
        },
        "status": [],
        "collections": [
            {
                "id": "e278b87e-0f9b-4c63-a34c-c8f0b3e91acf",
                "title": "Writable",
                "can_read": True,
                "can_write": True,
                "media_types": [MEDIA_TYPE],
                "objects": [],
                "manifest": [],
            },
            # Medallion keeps part of an object it refuses with 422, and then fails
            # to add others, so those go here.
            {
                "id": "0b6c4a1e-5d43-4f6e-8a3b-9c2d7e1f4a60",
                "title": "Refused",
                "can_read": True,
                "can_write": True,
                "media_types": [MEDIA_TYPE],
                "objects": [],
                "manifest": [],
            },
        ],
    },
}

config = {
    "backend": {"module_class": "MemoryBackend", "filename": str(output / "data.json")},
    "users": {"deniro": "taxi"},
    "taxii": {"max_page_size": 100},
}

(output / "data.json").write_text(json.dumps(data))
(output / "config.json").write_text(json.dumps(config))
