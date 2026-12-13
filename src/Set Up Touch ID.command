#!/bin/sh
# Run interactively in Terminal so macOS can ask the person for permission.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

if [ ! -t 0 ] || [ ! -t 1 ]; then
    echo 'Open Set Up Touch ID.command in Terminal to review and approve setup.' >&2
    exit 1
fi

script_directory=$(CDPATH= cd -P -- "$(/usr/bin/dirname -- "$0")" && pwd -P)
setup_script="$script_directory/enable-touch-id.sh"
if [ ! -f "$setup_script" ]; then
    echo 'Touch ID setup is missing. Reinstall Stay Awake, or use password approval.' >&2
    exit 1
fi

printf '%s\n' \
    'Stay Awake: Touch ID setup' \
    '' \
    'This enables fingerprint approval for Stay Awake and all sudo commands on this Mac.' \
    "It adds Apple's Touch ID rule to /etc/pam.d/sudo_local." \
    'You will enter your administrator password directly into sudo. It is never stored by Stay Awake.' \
    'If macOS asks, allow Terminal to administer this Mac.' \
    ''
printf 'Enable Touch ID? Type y to continue (y/N): '
confirmation=
if ! IFS= read -r confirmation; then
    printf '\nSetup canceled. Password approval is still available in Stay Awake.\n'
    exit 0
fi
case "$confirmation" in
    y|Y) ;;
    *)
        printf 'Setup canceled. Password approval is still available in Stay Awake.\n'
        exit 0
        ;;
esac

printf '\nEnter your administrator password when sudo asks. Characters will not appear as you type.\n'
if /usr/bin/sudo -k -- /bin/sh "$setup_script"; then
    printf '\nTouch ID setup is complete. Return to Stay Awake and click Start when ready.\n'
else
    result=$?
    printf '\nTouch ID setup did not complete. You can retry setup or use password approval in Stay Awake.\n' >&2
    exit "$result"
fi
