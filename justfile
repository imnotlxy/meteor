# Build the Flatpak and install it for the current user
flatpak:
    flatpak-builder --user --install-deps-from=flathub --force-clean --install flatpak-build flatpak/cc.lxy.meteor.yml
