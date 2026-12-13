#!/bin/sh
# Called only after the app explains the sudo-wide change and gets consent.
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
export PATH

if [ "$(/usr/bin/id -u)" -ne 0 ]; then
    echo 'Administrator access is required to enable Touch ID.' >&2
    exit 1
fi

sudo_config=/etc/pam.d/sudo
local_config=/etc/pam.d/sudo_local
if ! /usr/bin/grep -Eq '^[[:space:]]*auth[[:space:]]+include[[:space:]]+sudo_local[[:space:]]*(#.*)?$' "$sudo_config"; then
    echo 'This Mac does not support Touch ID setup through sudo_local. Use password approval instead.' >&2
    exit 1
fi

# A sufficient biometric rule must not bypass a site's extra authentication.
# Only enable it automatically for Apple's standard sudo authentication stack.
if ! /usr/bin/awk '
    { sub(/#.*/, "") }
    $1 != "auth" { next }
    { n++; if (NF != 3) invalid = 1 }
    n == 1 && !($2 == "include" && $3 == "sudo_local") { invalid = 1 }
    n == 2 && !($2 == "sufficient" && $3 == "pam_smartcard.so") { invalid = 1 }
    n == 3 && !($2 == "required" && $3 == "pam_opendirectory.so") { invalid = 1 }
    END { exit invalid || n != 3 ? 1 : 0 }
' "$sudo_config"; then
    echo 'sudo has custom authentication rules. It was left unchanged. Use password approval instead.' >&2
    exit 1
fi

if [ -L "$local_config" ] || { [ -e "$local_config" ] && [ ! -f "$local_config" ]; }; then
    echo 'The existing sudo_local configuration is not a regular file. It was left unchanged.' >&2
    exit 1
fi

if [ -f "$local_config" ]; then
    # Do not place a sufficient rule ahead of a custom authentication policy.
    if ! /usr/bin/awk '
        { sub(/#.*/, "") }
        NF == 0 { next }
        NF == 3 && $1 == "auth" && $2 == "sufficient" && $3 == "pam_tid.so" { next }
        { invalid = 1 }
        END { exit invalid ? 1 : 0 }
    ' "$local_config"; then
        echo 'sudo_local has custom authentication rules. It was left unchanged. Use password approval instead.' >&2
        exit 1
    fi
    if /usr/bin/grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_tid\.so[[:space:]]*(#.*)?$' "$local_config"; then
        exit 0
    fi
fi

setup_blocked() {
    echo "macOS blocked Touch ID setup. Run setup in Terminal and allow its request to administer this Mac. If access remains blocked, check Terminal's permissions in System Settings > Privacy & Security. Password approval is still available." >&2
    exit 1
}

if ! temporary=$(/usr/bin/mktemp /etc/pam.d/.stay-awake-touch-id.XXXXXX 2>/dev/null); then
    setup_blocked
fi
cleanup() {
    result=$?
    trap - EXIT HUP INT TERM
    /bin/rm -f "$temporary"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

{
    printf '%s\n' '# Touch ID for sudo, enabled with consent in Stay Awake.' 'auth       sufficient     pam_tid.so'
    if [ -f "$local_config" ]; then /bin/cat "$local_config"; fi
} > "$temporary"
/usr/sbin/chown root:wheel "$temporary"
/bin/chmod 644 "$temporary"
if ! /bin/mv -f "$temporary" "$local_config" 2>/dev/null; then
    setup_blocked
fi
