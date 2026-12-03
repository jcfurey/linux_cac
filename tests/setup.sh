#!/usr/bin/env bash
# Exercise real NSS databases and OpenSC without a reader or host changes.
set -eu
cd "$(dirname "$0")/.."
source ./cac_setup.sh
unset XDG_DATA_HOME

scratch="$(mktemp -d)"
trap 'rm -rf -- "$scratch"' EXIT
test_home="$scratch/home"
SUDO_USER="$(id -un)"
mkdir -p "$test_home" "$scratch/bin"
export PATH="$scratch/bin:$PATH"

# Only the OS, browser launch and external download boundaries are replaced.
root_check () { :; }
user_check () { ORIG_HOME="$test_home"; }
install_packages () { touch "$scratch/packages-ready"; }
as_user () {
    [[ -f "$scratch/packages-ready" ]] || return 1
    "$@"
}
pgrep () { return 1; }
systemctl () { [[ "$*" == 'enable --now pcscd.socket' ]]; }
wget () {
    [[ "$1" == -nv && "$2" == -O && "$4" == "$CERT_URL" ]] || return 1
    cp -- "$scratch/bundle.zip" "$3"
    dirname "$3" > "$scratch/download-dir"
}

bundle_member="Certificates_PKCS7_v5_14_DoD/Certificates_PKCS7_v5_14_DoD.der.p7b"
mkdir -p "$scratch/${bundle_member%/*}"
openssl req -x509 -newkey rsa:2048 -nodes -subj /CN=Linux-CAC-test \
    -keyout "$scratch/test.key" -out "$scratch/root.pem" 2>/dev/null
openssl req -new -newkey rsa:2048 -nodes -subj /CN=Linux-CAC-intermediate \
    -keyout "$scratch/intermediate.key" -out "$scratch/intermediate.csr" 2>/dev/null
printf 'basicConstraints=critical,CA:TRUE,pathlen:0\nkeyUsage=critical,keyCertSign,cRLSign\n' > "$scratch/ca.ext"
openssl x509 -req -in "$scratch/intermediate.csr" -CA "$scratch/root.pem" -CAkey "$scratch/test.key" \
    -CAcreateserial -extfile "$scratch/ca.ext" -out "$scratch/intermediate.pem" 2>/dev/null
openssl crl2pkcs7 -nocrl -certfile "$scratch/root.pem" -certfile "$scratch/intermediate.pem" \
    -outform DER -out "$scratch/$bundle_member"
(cd "$scratch" && zip -q bundle.zip "$bundle_member")
openssl x509 -in "$scratch/root.pem" -outform DER -out "$scratch/root.der"
fingerprint="$(openssl x509 -in "$scratch/root.pem" -noout -sha256 -fingerprint)"
fingerprint="${fingerprint#*=}"
fingerprint="${fingerprint//:/}"
root_nickname="Linux-CAC-test (${fingerprint:0:16})"
root="$test_home/.config/mozilla/firefox"
modern="$test_home/.local/share/pki/nssdb"
custom="$test_home/External Profile"
mkdir -p "$root/relative.default" "$root/unrelated.dir" "$modern" "$custom"
printf '[Profile0]\r\nPath=relative.default\r\n[Profile1]\nPath=%s\n[InstallABC]\nDefault=relative.default\n' \
    "$custom" > "$root/profiles.ini"
for binary in firefox-esr chromium google-chrome
do
    printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/$binary"
    chmod +x "$scratch/bin/$binary"
done
printf '#!/bin/sh\nexit 1\n' > "$scratch/bin/opensc-tool"
chmod +x "$scratch/bin/opensc-tool"
BROWSERS=('Firefox ESR:firefox-esr:firefox' 'Chromium:chromium:chromium' 'Chrome:google-chrome:chromium')

# An earlier installer may have used a different display name for OpenSC.
module="$(find_opensc_module)"
certutil -N -d "sql:$custom" --empty-password
modutil -dbdir "sql:$custom" -add 'Previous OpenSC name' -libfile "$module" -force >/dev/null
for pass in first second
do
    (main) > "$scratch/$pass.log"
    grep -q 'Certificate databases updated: 3' "$scratch/$pass.log"
    grep -q 'Total certificates imported: 6' "$scratch/$pass.log"
    [[ ! -e "$(cat "$scratch/download-dir")" ]]
    for db in "$root/relative.default" "$custom" "$modern"
    do
        certutil -L -d "sql:$db" -n "$root_nickname" >/dev/null
        certutil -L -d "sql:$db" | awk '
            /^Linux-CAC-test / && $NF == "CT,," { root = 1 }
            /^Linux-CAC-intermediate / && $NF !~ /[CT]/ { intermediate = 1 }
            END { exit !(root && intermediate) }
        '
        listing="$(modutil -dbdir "sql:$db" -list)"
        [[ "$(grep -c 'library name: .*opensc-pkcs11.so' <<< "$listing")" == 1 ]]
    done
done
[[ ! -e "$test_home/.pki" && ! -e "$root/unrelated.dir/cert9.db" ]]
grep -q 'Module already present' "$scratch/second.log"
grep -Fq 'OpenSC could not read a smart card' "$scratch/second.log"

# Current Chrome uses a custom XDG data directory when there is no legacy DB.
(
    test_home="$scratch/chrome-home"
    export XDG_DATA_HOME="$test_home/Custom Data"
    db="$XDG_DATA_HOME/pki/nssdb"
    mkdir -p "$db"
    BROWSERS=('Google Chrome:google-chrome:chromium')
    (main) > "$scratch/chrome.log"
    grep -Fq 'Certificate databases updated: 1' "$scratch/chrome.log"
    certutil -L -d "sql:$db" -n "$root_nickname" -r | cmp - "$scratch/root.der"
    modutil -dbdir "sql:$db" -list | grep -Fq "library name: $module"
    [[ ! -e "$test_home/.pki" && ! -e "$test_home/.local/share/pki" ]]
)

# Fresh Chromium, both DB locations, and a newly created Firefox default.
ORIG_HOME="$scratch/fresh"
databases=()
init_chromium_dbs
[[ -f "$ORIG_HOME/.pki/nssdb/cert9.db" ]]
mkdir -p "$ORIG_HOME/.local/share/pki/nssdb"
init_chromium_dbs
[[ "${#databases[@]}" == 2 ]]
export fixture_root="$ORIG_HOME/.mozilla/firefox"
cat > "$scratch/bin/firefox-esr" <<'BROWSER'
#!/bin/sh
mkdir -p "$fixture_root/initial.default"
printf '[Profile0]\nPath=initial.default\n' > "$fixture_root/profiles.ini"
BROWSER
init_browser_profile_dbs firefox-esr
[[ -f "$fixture_root/initial.default/cert9.db" ]]

expect_status () {
    local expected="$1" actual=0
    shift
    ("$@") > "$scratch/failure.log" 2>&1 || actual=$?
    if [[ "$actual" != "$expected" ]] || grep -q 'Setup complete' "$scratch/failure.log"
    then
        cat "$scratch/failure.log" >&2
        echo "Expected exit $expected from $*, got $actual" >&2
        exit 1
    fi
}

expect_status "$E_BROWSER" ask_yes_no 'Close browsers?' </dev/null
[[ ! '/usr/bin/editor firefox.txt' =~ $(browser_process_pattern firefox) ]]
[[ '/opt/google/chrome/chrome --browser' =~ $(browser_process_pattern google-chrome) ]]

with_missing_module () {
    find_opensc_module () { return 1; }
    main
}
with_service_failure () {
    systemctl () { return 1; }
    main
}
with_unloadable_module () {
    user_check () { ORIG_HOME="$scratch/no-library"; }
    BROWSERS=('Chromium:chromium:chromium')
    find_opensc_module () { echo "$scratch/missing.so"; }
    main
}
expect_status "$E_DATABASE" with_missing_module
expect_status "$E_DATABASE" with_unloadable_module
expect_status 1 with_service_failure

# Firefox Snap uses the Debian multiarch OpenSC package. Run the installer
# twice with real NSS tools and a stand-in for the snap service and launcher.
if [ -f /etc/debian_version ]
then
    (
        detect_os () { OS_FAMILY=debian; }
        install_native_firefox () { touch "$scratch/unexpected-migration"; return 1; }
        test_home="$scratch/snap-home"
        export snap_fixture="$test_home/snap/firefox/common/.mozilla/firefox"
        mkdir -p "$test_home/bin"
        export PATH="$test_home/bin:$PATH"
        printf '#!/bin/sh\nexec /snap/bin/firefox "$@"\n' > "$test_home/bin/firefox"
        cat > "$test_home/bin/snap" <<'SNAP'
#!/bin/sh
set -eu
case "$1 $2" in
    'list firefox') exit 0 ;;
    'connections firefox')
        slot=-
        [ ! -e "$snap_fixture.connected" ] || slot=:pcscd
        printf 'pcscd  firefox:pcscd  %s  manual\n' "$slot" ;;
    'connect firefox:pcscd')
        [ ! -e "$snap_fixture.fail" ] && [ ! -e "$snap_fixture.connected" ] || exit 1
        touch "$snap_fixture.connected" ;;
    'run firefox')
        [ -e "$snap_fixture.connected" ] && [ ! -e "$snap_fixture/profiles.ini" ] || exit 1
        mkdir -p "$snap_fixture/First profile" "$snap_fixture/second"
        printf '[Profile0]\nPath=First profile\n[Profile1]\nPath=second\n' > "$snap_fixture/profiles.ini" ;;
    *) exit 1 ;;
esac
SNAP
        chmod +x "$test_home/bin/"{snap,firefox}
        BROWSERS=('Firefox:firefox:firefox')
        mkdir "$test_home/sudo-path"
        ln -s "$test_home/bin/snap" "$test_home/sudo-path/snap"
        (
            OS_FAMILY=debian
            snap_ff=false
            selected_browsers=()
            found_browsers=()
            PATH="$test_home/sudo-path" browser_check
            [[ "$snap_ff" == true && "${#selected_browsers[@]}" == 0 ]]
        )
        mkdir -p "${snap_fixture%/*}" "$test_home/.mozilla/firefox/native"
        printf '[Profile0]\nPath=native\n' > "$test_home/.mozilla/firefox/profiles.ini"
        snap_module="$(find_opensc_module snap)"
        for pass in first second
        do
            (main) </dev/null > "$scratch/snap-$pass.log"
            grep -Fq 'Configured browser(s): Firefox (Snap)' "$scratch/snap-$pass.log"
            grep -q 'Certificate databases updated: 2' "$scratch/snap-$pass.log"
            for db in "$snap_fixture/First profile" "$snap_fixture/second"
            do
                certutil -L -d "sql:$db" -n "$root_nickname" -r | cmp - "$scratch/root.der"
                listing="$(modutil -dbdir "sql:$db" -list)"
                [[ "$(grep -Fc "library name: $snap_module" <<< "$listing")" == 1 ]]
            done
        done
        [[ ! -e "$test_home/.mozilla/firefox/native/cert9.db" ]]

        # A failed connection cannot report success or silently remove Firefox.
        rm "$snap_fixture.connected"
        touch "$snap_fixture.fail"
        expect_status "$E_BROWSER" main </dev/null
        grep -Fq 'Could not connect firefox:pcscd' "$scratch/failure.log"
        [[ ! -e "$scratch/unexpected-migration" ]]

        # A native Firefox launcher can coexist with an installed snap.
        rm "$snap_fixture.fail"
        printf '#!/bin/sh\nexit 1\n' > "$test_home/bin/firefox"
        (main) </dev/null > "$scratch/coexist.log"
        grep -Fq 'Configured browser(s): Firefox Firefox (Snap)' "$scratch/coexist.log"
        grep -q 'Certificate databases updated: 3' "$scratch/coexist.log"
        certutil -L -d "sql:$test_home/.mozilla/firefox/native" -n "$root_nickname" >/dev/null

        # A host-only library alias may load in modutil outside confinement.
        # A successful result must always leave the snap-visible path registered.
        db="$scratch/old-snap-registration"
        mkdir "$db"
        ln -s "$snap_module" "$db/opensc-pkcs11.so"
        certutil -N -d "sql:$db" --empty-password
        modutil -dbdir "sql:$db" -add "$MODULE_NAME" -libfile "$db/opensc-pkcs11.so" -force >/dev/null
        if load_pkcs11_module "$db" "$snap_module" snap > "$scratch/old-module.log" 2>&1
        then
            listing="$(modutil -dbdir "sql:$db" -list)"
            grep -Fq "library name: $snap_module" <<< "$listing"
        else
            grep -Fq "module filename should be $snap_module" "$scratch/old-module.log"
        fi
    )
fi

printf 'invalid PKCS#7 bundle\n' > "$scratch/$bundle_member"
(cd "$scratch" && zip -q bundle.zip "$bundle_member")
expect_status "$E_DATABASE" main
grep -Fq 'Could not read the DoD PKCS#7 certificate bundle' "$scratch/failure.log"
[[ ! -e "$(cat "$scratch/download-dir")" ]]

# Keep the snap installed until a single source profile, including dotfiles,
# has actually been copied to the native installation's default.
ORIG_HOME="$scratch/migration"
snap_profile="$ORIG_HOME/snap/firefox/common/.mozilla/firefox"
native="$ORIG_HOME/.config/mozilla/firefox"
DWNLD_DIR="$scratch/backup"
mkdir -p "$snap_profile/source" "$native/active" "$native/other" "$DWNLD_DIR"
printf '[Profile0]\nPath=source\n' > "$snap_profile/profiles.ini"
printf '[Profile0]\nPath=other\n[Profile1]\nPath=active\n[InstallABC]\nDefault=active\n' > "$native/profiles.ini"
touch "$snap_profile/source/.bookmark-fixture"

install_native_firefox () { :; }
check_for_ff_pin () { :; }
repin_firefox () { :; }
snap () {
    [[ "$*" == 'remove firefox' && -f "$native/active/.bookmark-fixture" ]] || return 1
    touch "$scratch/snap-removed"
}
backup_exists=false
databases=()
reconfigure_firefox <<< y
[[ -e "$scratch/snap-removed" && ! -e "$native/other/.bookmark-fixture" ]]

# Multiple source profiles must leave the snap in place.
mkdir "$snap_profile/second"
printf '[Profile1]\nPath=second\n' >> "$snap_profile/profiles.ini"
rm "$scratch/snap-removed"
expect_status 1 reconfigure_firefox <<< y
[[ ! -e "$scratch/snap-removed" ]]
