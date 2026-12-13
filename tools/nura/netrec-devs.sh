#!/bin/sh
# Nura netrec recovery — partition discovery without udev.
#
# The mainline kernel exposes the UFS LUNs as /dev/sda../dev/sdf and the GPT
# partitions as /dev/sdXN (partition number == GPT entry, confirmed for sagit:
# recovery=sda15, cache=sda16, misc=sda9, persist=sda14, modem=sde41).
# LUN letter order is *not* assumed: partitions are found by their size in
# 512-byte sectors via sysfs, then validated by content (ext4/vfat mount).
#
# Size map measured from the R12 GPT backup (see recon/r13-notes.md):
#   misc      sda9          4 MiB     = 8192   sectors
#   persist   sda14        64 MiB     = 131072 sectors
#   recovery  sda15        64 MiB     = 131072 sectors
#   cache     sda16       256 MiB     = 524288 sectors
#   fsg       sde34         8 MiB     = 16384  sectors
#   boot      sde40        64 MiB     = 131072 sectors
#   modem     sde41       192 MiB     = 393216 sectors
#   fsc       sdf1          8 KiB     = 16     sectors
#   modemst1  sdf4          8 MiB     = 16384  sectors
#   modemst2  sdf5          8 MiB     = 16384  sectors

NETREC_SYS_BLOCK=${NETREC_SYS_BLOCK:-/sys/class/block}
NETREC_DEV_DIR=${NETREC_DEV_DIR:-/dev}

dev_sectors() { cat "$NETREC_SYS_BLOCK/$1/size" 2>/dev/null; }

# all partition block devices (sdXN), sorted, one per line
dev_list_partitions() {
    for _b in "$NETREC_SYS_BLOCK"/sd*[0-9]*; do
        [ -e "$_b" ] || continue
        _n=${_b##*/}
        case "$_n" in
            sd[a-z][0-9]|sd[a-z][0-9][0-9]) echo "$_n" ;;
        esac
    done
}

# disk name (sda) of partition sda15
dev_disk_of() {
    case "$1" in
        sd[a-z][0-9])   echo "${1%[0-9]}" ;;
        sd[a-z][0-9][0-9]) echo "${1%[0-9][0-9]}" ;;
        *) echo "" ;;
    esac
}

# devs_by_size <sectors> -> partition names
devs_by_size() {
    _want=$1
    for _n in $(dev_list_partitions); do
        [ "$(dev_sectors "$_n")" = "$_want" ] && echo "$_n"
    done
}

# dev_path <partition-name> -> /dev/sda15
dev_path() { echo "$NETREC_DEV_DIR/$1"; }

# generic discovery: find the unique partition with the expected size
# first_found_by_size <sectors> : echoes first name
# (only used where the size is unique on the device, see map above)
first_unique_by_size() {
    _want=$1
    _seen=0
    _name=""
    for _n in $(devs_by_size "$_want"); do
        _seen=$((_seen + 1))
        _name=$_n
    done
    [ "$_seen" -eq 1 ] && echo "$_name"
    return 0
}

# ---- content validation ---------------------------------------------------
is_ext4() {
    dd if="$1" bs=1 skip=1080 count=2 2>/dev/null | od -An -tx1 | tr -d ' \n' \
        | grep -Eq '^53ef$'
}

is_vfat() {
    dd if="$1" bs=1 skip=54 count=3 2>/dev/null | od -An -tx1 | tr -d ' \n' \
        | grep -Eq '^464154$|^504154$'
}

# validate a candidate cache partition by actually mounting it read-only
mount_cache_dev() {
    _dev=$1
    mkdir -p "$CACHE_DIR"
    umount "$CACHE_DIR" 2>/dev/null
    for _opt in rw rw,noload ro ro,noload; do
        if mount -t ext4 -o "$_opt" "$_dev" "$CACHE_DIR" 2>>"$LOG"; then
            echo "$_opt"
            return 0
        fi
    done
    return 1
}

# find and mount cache; echoes device on success
find_cache() {
    # mount_cache_dev echoes the mount option ("rw"/"ro"); capture it so it does
    # not pollute the device path printed on stdout (it corrupted
    # /run/netrec.devs into "DEV_CACHE=rw" + "/dev/sda16" lines).
    for _n in $(devs_by_size 524288); do
        _d=$(dev_path "$_n")
        if _opt=$(mount_cache_dev "$_d" 2>>"$LOG"); then
            echo "$_d"
            return 0
        fi
    done
    # fallback (lead-verified static path)
    if [ -b "$NETREC_CACHE_FALLBACK" ] && _opt=$(mount_cache_dev "$NETREC_CACHE_FALLBACK" 2>>"$LOG"); then
        echo "$NETREC_CACHE_FALLBACK"
        return 0
    fi
    return 1
}

# find misc = the unique 4 MiB partition on the same LUN as the cache partition
# (GPT: only sda9 has 4 MiB on that LUN; sde's 4 MiB tz/mdtpsecapp live on another LUN)
find_misc() {
    _cache=$1
    if [ -n "$_cache" ]; then
        _cd=$(dev_disk_of "${_cache##*/}")
        for _n in $(devs_by_size 8192); do
            [ "$(dev_disk_of "$_n")" = "$_cd" ] && { echo "$(dev_path "$_n")"; return 0; }
        done
    fi
    for _n in $(devs_by_size 8192); do
        [ -b "$(dev_path "$_n")" ] && { echo "$(dev_path "$_n")"; return 0; }
    done
    echo ""
    return 0
}

# find modem = unique 192 MiB vfat partition with image/modem.mdt
find_modem() {
    for _n in $(devs_by_size 393216); do
        _d=$(dev_path "$_n")
        mkdir -p /firmware
        umount /firmware 2>/dev/null
        if mount -t vfat -o ro "$_d" /firmware 2>>"$LOG"; then
            if [ -f /firmware/image/modem.mdt ]; then
                echo "$_d"
                return 0
            fi
            umount /firmware
        fi
    done
    if [ -b "$NETREC_MODEM_FALLBACK" ]; then
        umount /firmware 2>/dev/null
        if mount -t vfat -o ro "$NETREC_MODEM_FALLBACK" /firmware 2>>"$LOG" \
           && [ -f /firmware/image/modem.mdt ]; then
            echo "$NETREC_MODEM_FALLBACK"
            return 0
        fi
    fi
    return 1
}

# rmtfs -P looks for EFS partitions under /dev/disk/by-partlabel (created by
# udev normally; we build the links ourselves from the size signatures).
#   disk with exactly two 8 MiB partitions = sdf: fsc(8 KiB), modemst1, modemst2
#   disk of the modem partition        = sde: fsg is its only 8 MiB partition
setup_rmtfs_partlabels() {
    _modem=$1
    _partdir="$NETREC_DEV_DIR/disk/by-partlabel"
    mkdir -p "$_partdir"
    _fsg=""
    _modemst1=""
    _modemst2=""
    _fsc=""

    if [ -n "$_modem" ]; then
        _md=$(dev_disk_of "${_modem##*/}")
        for _n in $(devs_by_size 16384); do
            [ "$(dev_disk_of "$_n")" = "$_md" ] && _fsg=$_n
        done
    fi

    # disk that carries two 8 MiB partitions (modemst1/2) -> also carries fsc
    for _dsk in $(for _n in $(devs_by_size 16384); do dev_disk_of "$_n"; done | sort -u); do
        _cnt=0
        for _n in $(devs_by_size 16384); do
            [ "$(dev_disk_of "$_n")" = "$_dsk" ] && _cnt=$((_cnt + 1))
        done
        if [ "$_cnt" -eq 2 ]; then
            for _n in $(devs_by_size 16384); do
                [ "$(dev_disk_of "$_n")" = "$_dsk" ] || continue
                if [ -z "$_modemst1" ]; then _modemst1=$_n; else _modemst2=$_n; fi
            done
            for _n in $(devs_by_size 16); do
                [ "$(dev_disk_of "$_n")" = "$_dsk" ] && _fsc=$_n
            done
            break
        fi
    done

    for _pair in "fsg:$_fsg" "fsc:$_fsc" "modemst1:$_modemst1" "modemst2:$_modemst2"; do
        _lbl=${_pair%%:*}
        _n=${_pair##*:}
        [ -n "$_n" ] && ln -sf "../../$_n" "$_partdir/$_lbl" && log "partlabel $_lbl -> $_n"
    done
    return 0
}
