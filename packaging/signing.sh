# Build-time only. Pin the team and certificate class, not a renewable leaf hash.
roster_team=P756R6XU8V

# CI passes the temporary import keychain; local builds search the user's keychains.
select_roster_identity() {
  identities=$(/usr/bin/security find-identity -v -p codesigning "$@" |
    awk -v team="$roster_team" -v selected="${CODESIGN_IDENTITY:-}" '
      /"Developer ID Application: / && $NF == "(" team ")\"" &&
      (!length(selected) || toupper(selected) == $2) { print $2 }')
  case "$identities" in
    '') echo "A valid Developer ID Application identity for team $roster_team is required." >&2; return 1;;
    *'
'*) echo "Multiple Developer ID Application identities for team $roster_team. Set CODESIGN_IDENTITY to one certificate hash." >&2; return 1;;
  esac
  export CODESIGN_IDENTITY="$identities"
}

# Check the actual signed product, independently of the keychain display name.
verify_roster_signature() {
  /usr/bin/codesign --verify --strict -R="anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = \"$roster_team\"" "$1"
}
