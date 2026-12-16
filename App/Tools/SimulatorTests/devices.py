"""Pick compatible iPhone and iPad simulators on the selected Xcode image."""
import json
import re
import sys


def select_devices(runtimes, sdk_text):
    sdk_version = re.fullmatch(r"(\d+)(?:\.(\d+)(?:\.\d+)?)?", sdk_text.strip())
    if not sdk_version:
        return None, None
    sdk = (int(sdk_version[1]), int(sdk_version[2] or 99))
    phones, tablets = [], []
    for runtime, devices in runtimes.items():
        found = re.search(r"(?:^|\.)SimRuntime\.iOS-(\d+)-(\d+)(?:-\d+)?$", runtime)
        if not found:
            continue
        version = tuple(map(int, found.groups()))
        if version < (17, 0) or version > sdk:
            continue
        for device in devices:
            name, udid = device.get("name", ""), device.get("udid")
            if not device.get("isAvailable", True) or not udid:
                continue
            if name.startswith("iPhone"):
                number = re.search(r"iPhone (\d+)", name)
                # The newest generation, preferring the plain model.
                phones.append((version, int(number[1]) if number else 0, -len(name), name, udid))
            elif name.startswith("iPad"):
                # Keep a full-size workspace even when only smaller devices
                # have the newest runtime. A17 Pro is the mini's chip name.
                large = re.search(r"\b(?:13|12\.9)-inch\b", name)
                size = 2 if large else 0 if name.startswith("iPad mini") else 1
                tablets.append((version, size, name.startswith("iPad Pro"), name, udid))

    def tablet_priority(device):
        version, size, pro, name, udid = device
        return size, version, pro, name, udid

    return max(phones, default=None), max(tablets, key=tablet_priority, default=None)


if __name__ == "__main__":
    with open(sys.argv[1]) as file:
        phone, tablet = select_devices(json.load(file)["devices"], sys.argv[2])
    if not phone:
        sys.exit("No compatible iPhone simulator is installed on this Mac.")
    for key, device in [("UDID", phone), ("IPAD_UDID", tablet)]:
        if not device:
            print("::warning::No compatible iPad simulator, only the phone suite can run.", file=sys.stderr)
            continue
        version, _, _, name, udid = device
        print(f"Using {name} with iOS {version[0]}.{version[1]}", file=sys.stderr)
        print(f"{key}={udid}")
