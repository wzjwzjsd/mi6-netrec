/**
 * ui_strings.h — shared UI constants of the Nura Recovery GUI (v3).
 *
 * The UI code keeps bilingual copy inline as T("中文", "English") so the
 * language toggle can switch every label; tools/extract_chars.py scans
 * src/ui.c + src/backend_*.c to build the CJK font subset.
 */
#ifndef NETREC_UI_STRINGS_H
#define NETREC_UI_STRINGS_H

#define S_APP_VERSION    "Nura Recovery GUI 3.0"
#define S_BRAND          "Nura Recovery"
#define S_BRAND_SUB      "恢复环境"
#define S_CANCEL         "取消"
#define S_CLOSE          "关闭"
#define S_CONFIRM        "确认"

#endif /* NETREC_UI_STRINGS_H */
