#!/bin/sh
# Nura netrec recovery — Qualcomm modem firmware staging (sourced).
#
# Firmware split (see docs/nura-recovery.md):
#   * in-image (small, from pmOS firmware-xiaomi-sagit 1-r2):
#       mba.mbn (230 KB), wlanmdsp.mbn (2.7 MB), modemuw.jsn,
#       ath10k/WCN3990/hw1.0/{board-2.bin, firmware-5.bin}
#   * runtime (large, from the stock modem partition, sde41 / 192 MiB vfat):
#       modem.mdt (8.4 KB ELF header + packed hash table) -> modem.mbn
#       modem.b02..b28 segment files (the kernel requests them by name)
#
# The 6.0 kernel's q6v5_mpss_load() supports split firmware: it requests the
# fw_name from DT ("qcom/msm8998/xiaomi/modem.mbn"), parses the ELF header and,
# for segments whose p_offset+p_filesz do not fit in that file, falls back to
# request_firmware_into_buf() with the name suffix replaced by bNN
# (drivers/remoteproc/qcom_q6v5_mss.c @ 90169e6e, verified in R13).
# So a symlink modem.mbn -> stock modem.mdt is __not__ wrong: it is exactly the
# split-loader trigger.  The 56.4 MB single-file modem.mbn is only needed when
# /cache/nura-fw/modem.mbn is provided as an override.

FW_QCOM=/lib/firmware/qcom/msm8998/xiaomi
FW_ATH=/lib/firmware/ath10k/WCN3990/hw1.0

fw_stage() {
    _modem_dev=$1
    mkdir -p "$FW_QCOM" "$FW_ATH" "$NETREC_FW_DIR"

    # --- ath10k board/firmware (in image; /cache override optional) ---------
    if [ -f "$NETREC_FW_DIR/board-2.bin" ]; then
        ln -sf "$NETREC_FW_DIR/board-2.bin" "$FW_ATH/board-2.bin"
        log "fw: board-2.bin <- /cache override"
    fi
    if [ -f "$NETREC_FW_DIR/firmware-5.bin" ]; then
        ln -sf "$NETREC_FW_DIR/firmware-5.bin" "$FW_ATH/firmware-5.bin"
        log "fw: firmware-5.bin <- /cache override"
    fi

    # --- small qcom firmware: /cache override > stock modem partition -------
    # The image is firmware-free: mba/wlanmdsp/modemuw are only available from
    # the stock modem partition (or a /cache/nura-fw override during debugging).
    for _f in mba.mbn wlanmdsp.mbn modemuw.jsn; do
        if [ -f "$NETREC_FW_DIR/$_f" ]; then
            ln -sf "$NETREC_FW_DIR/$_f" "$FW_QCOM/$_f"
            log "fw: $_f <- /cache override"
        elif [ -n "$_modem_dev" ] && [ -f "/firmware/image/$_f" ]; then
            ln -sf "/firmware/image/$_f" "$FW_QCOM/$_f"
            log "fw: $_f <- stock modem partition ($(wc -c <"/firmware/image/$_f") bytes)"
        else
            log "fw: ERROR $_f missing (no stock modem partition mounted, no /cache override)"
            _fw_missing=1
        fi
    done
    [ "${_fw_missing:-0}" = "0" ] || log "fw: WARNING modem firmware incomplete - modem boot will fail"

    # --- modem firmware (large): split from stock partition, or override ----
    rm -f "$FW_QCOM"/modem.b?? 2>/dev/null
    if [ -f "$NETREC_FW_DIR/modem.mbn" ]; then
        ln -sf "$NETREC_FW_DIR/modem.mbn" "$FW_QCOM/modem.mbn"
        log "fw: modem.mbn <- /cache single-file override ($(wc -c <"$NETREC_FW_DIR/modem.mbn") bytes)"
    elif [ -n "$_modem_dev" ] && [ -f /firmware/image/modem.mdt ]; then
        ln -sf /firmware/image/modem.mdt "$FW_QCOM/modem.mbn"
        _n=0
        for _seg in /firmware/image/modem.b[0-9][0-9]; do
            [ -f "$_seg" ] || continue
            ln -sf "$_seg" "$FW_QCOM/${_seg##*/}"
            _n=$((_n + 1))
        done
        log "fw: modem-split: modem.mbn -> stock modem.mdt ($(wc -c </firmware/image/modem.mdt) bytes), $_n segment files linked"
    else
        log "fw: ERROR no modem firmware available (no stock modem partition and no /cache/nura-fw/modem.mbn)"
        return 1
    fi

    # --- fallbacks when a stock modem partition exists ----------------------
    if [ -n "$_modem_dev" ]; then
        [ -f "$FW_QCOM/wlanmdsp.mbn" ] || ln -sf /firmware/image/wlanmdsp.mbn "$FW_QCOM/wlanmdsp.mbn"
        [ -f "$FW_QCOM/modemuw.jsn" ] || ln -sf /firmware/image/modemuw.jsn "$FW_QCOM/modemuw.jsn"
    fi

    log "fw: staged files:"
    ls -l "$FW_QCOM" >>"$LOG" 2>&1
    ls -l "$FW_ATH" >>"$LOG" 2>&1
    return 0
}

# switch everything to the stock Xiaomi firmware versions (retry path)
fw_prefer_stock() {
    if [ ! -f /firmware/image/mba.mbn ]; then
        log "fw-retry: no /firmware/image/mba.mbn, cannot switch to stock mba"
        return 1
    fi
    ln -sf /firmware/image/mba.mbn "$FW_QCOM/mba.mbn"
    [ -f /firmware/image/wlanmdsp.mbn ] && ln -sf /firmware/image/wlanmdsp.mbn "$FW_QCOM/wlanmdsp.mbn"
    log "fw-retry: mba.mbn/wlanmdsp.mbn -> stock modem partition"
    return 0
}
