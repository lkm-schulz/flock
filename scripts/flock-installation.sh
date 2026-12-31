# Shared by the source installer and the bundler. Only release packaging passes an empty ID.
bundle_id=dev.flock.Flock
label=dev.flock.flockd
scheme=flock
display_name=Flock
case "$install_id" in
    ''|main) ;;
    dev) display_name="Flock Dev" ;;
    dev.*)
        slug=${install_id#dev.}
        case "$slug" in
            ''|-*|*-|*[!a-z0-9-]*) echo "flock: invalid build name: $slug" >&2; exit 2 ;;
        esac
        if [ "${#slug}" -gt 48 ]; then
            echo "flock: build name exceeds 48 characters" >&2
            exit 2
        fi
        title=$(printf '%s' "$slug" | awk '{print toupper(substr($0,1,1)) substr($0,2)}')
        display_name="Flock Dev ($title)"
        ;;
    *) echo "flock: invalid installation ID: $install_id" >&2; exit 2 ;;
esac

if [ -n "$install_id" ]; then
    bundle_id=$bundle_id.$install_id
    label=$label.$install_id
    scheme=flock-$(printf '%s' "$install_id" | tr . -)
fi
