flatpak_builder := "flatpak-builder --user --install-deps-from=flathub --force-clean"
flatpak_manifest := "flatpak/cc.lxy.meteor.yml"

# Build the Flatpak into flatpak-build without installing it
flatpak:
    {{ flatpak_builder }} flatpak-build {{ flatpak_manifest }}

# Build the Flatpak and install it for the current user
flatpak-install:
    {{ flatpak_builder }} --install flatpak-build {{ flatpak_manifest }}
