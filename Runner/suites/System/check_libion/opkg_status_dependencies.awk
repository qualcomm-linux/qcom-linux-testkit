# Extract opkg Depends fields while preserving colons in dependency versions.
{
    dependency_line = $0
    if (tolower(dependency_line) ~ /^[[:space:]]*depends:/) {
        sub(/^[[:space:]]*[^:]*:[[:space:]]*/, "", dependency_line)
        print dependency_line
    }
}
