"""Pick compatible iPhone and iPad simulators on the selected Xcode image."""
import json
import re
import sys


def select_devices(runtimes, sdk_text):
    numbers = [int(n) for n in re.findall(r"\d+", sdk_text)]
    sdk = (numbers[0], numbers[1] if len(numbers) > 1 else 99) if numbers else None
    phones, tablets = [], []
    for runtime, devices in runtimes.items():
        found = re.search(r"SimRuntime\.iOS-(\d+)-(\d+)", runtime)
        if not found:
            continue
        version = tuple(map(int, found.groups()))
        if version < (17, 0) or (sdk and version > sdk):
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
                # The 13-inch model fits both the grouped and the stacked layouts.
                tablets.append((version, "13-inch" in name, "Pro" in name, name, udid))
    return max(phones, default=None), max(tablets, default=None)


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
