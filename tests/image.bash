#!/usr/bin/env bash

imageFile() {
    local loopPrefix

    if [[ $1 == "mount" ]]; then
        loopPrefix="$(kpartx -asv "$2" | grep -oE "loop([0-9]+)" | head -n 1)"

        mkdir -p tests/{fs,kernel,dtb}
        mount -o rw -t ext4 "/dev/mapper/${loopPrefix}p2" "tests/fs"
        mount -o rw -t vfat "/dev/mapper/${loopPrefix}p1" "tests/fs/boot"
        sync
    elif [[ $1 == "umount" ]]; then
        sync
        umount tests/fs/boot
        umount tests/fs
        kpartx -d "$2"
    fi
}

if [[ $1 == "setup" ]]; then
    if ! [[ -f $3 ]]; then
        # Raspberry Pi Downloads Signing Keys, pinned by full fingerprint and
        # kept in a separate keyring so that only they can verify the image.
        # The 2025 key signs images released from late 2026 onwards.
        signingKeys=(
            "54C3DD610D9D1B4AF82A37758738CD6B956F460C"
            "F4AADD86C4687D69AE04543E796C114AD12B2292"
        )
        GNUPGHOME="$(mktemp -d)"
        export GNUPGHOME
        curl -sf -L "https://downloads.raspberrypi.org/raspios_lite_armhf_latest" -o "$2" || exit 1
        curl -sf "$(curl "https://downloads.raspberrypi.org/raspios_lite_armhf_latest" -s -L -I  -o /dev/null -w '%{url_effective}')".sig -o "${2}.sig" || exit 1
        gpg -q --keyserver keyserver.ubuntu.com --recv-keys "${signingKeys[@]}" || exit 1
        if ! gpg -q --trust-model always --verify "${2}.sig" "$2"; then
            echo "ERROR: Signature verification failed for ${2}."
            exit 1
        fi
        rm -rf "$GNUPGHOME"
        unset GNUPGHOME
        xz "$2" -d || exit 1
    fi
    qemu-img resize -f raw "$3" 4G
    echo ", +" | sfdisk -N 2 "$3"
    imageFile "mount" "$3"
    sed -i -e "s|DATESED|$(date)|" tests/run.exp
    rsync -avr --exclude="*.img" --exclude="*.sig" --exclude="tests/fs" --exclude="tests/dtb" --exclude="tests/kernel" ./ tests/fs/opt/zram-config
    systemd-nspawn --directory="tests/fs" /opt/zram-config/tests/install-packages.bash
    echo "set enable-bracketed-paste off" >> tests/fs/etc/inputrc  # Prevents weird character output
    cp tests/fs/boot/kernel* tests/kernel
    # Build a DTB with the PL011 UART on the serial console (disable-bt) and the
    # Wi-Fi SDIO controller disabled, since QEMU does not emulate it.
    fdtoverlay -i tests/fs/boot/bcm2710-rpi-3-b-plus.dtb -o custom.dtb tests/fs/boot/overlays/disable-bt.dtbo
    fdtput -t s custom.dtb /soc/mmcnr@7e300000 status disabled
    imageFile "umount" "$3"
elif [[ $1 == "copy-logs" ]]; then
    imageFile "mount" "$2"
    cp tests/fs/opt/zram-config/logs.tar.gz logs.tar.gz
    imageFile "umount" "$2"
fi

# vim: ts=4 sts=4 sw=4 et
