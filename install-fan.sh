#!/bin/bash
set -euo pipefail

label=se.richardtran.megamind.touchbar.fan
service="system/$label"
plist="/Library/LaunchDaemons/$label.plist"
helper="/Library/PrivilegedHelperTools/$label-public"
socket_directory=/var/run/megamind-fan

if [[ "$UID" -lt 501 || $(/usr/sbin/sysctl -n hw.model) != Mac14,7 ]]; then
    echo "Run as your regular user on a 13-inch M2 MacBook Pro (Mac14,7)." >&2
    exit 1
fi

if [[ "${1:-}" == --uninstall ]]; then
    if [[ ! -f "$plist" || ! -f "$helper" ]] ||
       [[ $(/usr/libexec/PlistBuddy -c 'Print :ProgramArguments:0' "$plist") != "$helper" ]]; then
        echo "This repository's helper is not installed." >&2
        exit 1
    fi
    if [[ -e "$socket_directory/override" ]]; then
        echo "Return the fan to Auto in the panel first." >&2
        exit 1
    fi
    if /bin/launchctl print "$service" >/dev/null 2>&1; then
        /usr/bin/sudo /bin/launchctl bootout "$service"
    fi
    /usr/bin/sudo /bin/rm "$plist" "$helper"
    exit 0
fi

build=${1:-"$PWD/build"}
if [[ -e "$plist" || -e "$helper" || -e "$socket_directory/override" ]] ||
   /bin/launchctl print "$service" >/dev/null 2>&1; then
    echo "An existing Megamind helper or control session was found." >&2
    exit 1
fi
/usr/bin/codesign --verify --strict "$build/megamind-fan"
/usr/bin/codesign --verify --strict "$build/megamind-touchbar"

scratch=$(/usr/bin/mktemp -d)
trap '/bin/rm -rf "$scratch"' EXIT
config="$scratch/helper.plist"
/usr/bin/plutil -create xml1 "$config"
/usr/bin/plutil -insert Label -string "$label" "$config"
/usr/bin/plutil -insert ProgramArguments -json "[\"$helper\",\"$UID\"]" "$config"
/usr/bin/plutil -insert RunAtLoad -bool true "$config"
/usr/bin/plutil -insert KeepAlive -json '{"SuccessfulExit":false}' "$config"
/usr/bin/plutil -lint "$config"

echo "Install the optional Megamind fan helper as a system service."
/usr/bin/sudo -v
installed_helper=false
installed_plist=false
rollback() {
    if [[ "$installed_plist" == true ]]; then
        /usr/bin/sudo /bin/launchctl bootout "$service" 2>/dev/null || true
        /usr/bin/sudo /bin/rm -f "$plist"
    fi
    if [[ "$installed_helper" == true ]]; then /usr/bin/sudo /bin/rm -f "$helper"; fi
}
trap 'rollback' ERR
/usr/bin/sudo /bin/mkdir -p /Library/PrivilegedHelperTools
/usr/bin/sudo /usr/bin/install -o root -g wheel -m 755 "$build/megamind-fan" "$helper"
installed_helper=true
/usr/bin/sudo /usr/bin/install -o root -g wheel -m 644 "$config" "$plist"
installed_plist=true
/usr/bin/sudo /bin/launchctl bootstrap system "$plist"
for ((attempt=0; attempt<20; attempt++)); do
    if "$build/megamind-touchbar" --check-fan-helper; then
        echo "Megamind fan helper is running."
        exit 0
    fi
    sleep 0.5
done
echo "The helper did not answer the panel." >&2
rollback
exit 1
