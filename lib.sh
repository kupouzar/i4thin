# Sourced by the scripts: settings from config.env, else the example's defaults.
I4_ROOT=${I4_ROOT:-${0:a:h}}
while [[ ! -f $I4_ROOT/config.example.env && $I4_ROOT != / ]]; do I4_ROOT=${I4_ROOT:h}; done
source $I4_ROOT/config.example.env
[[ -f $I4_ROOT/config.env ]] && source $I4_ROOT/config.env
export I4_ROOT I4_VM I4_DEV_VM VPHONE_BUNDLE I4_HOST I4_VPN_MAC I4_LISTEN
VPHONE_CLI="$VPHONE_BUNDLE/Contents/MacOS/vphone-cli"
GUEST_RESOURCES="$VPHONE_BUNDLE/Contents/Resources/guest-resources"
