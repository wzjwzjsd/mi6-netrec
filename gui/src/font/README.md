# GUI 字体数据的来源与许可证

`gui/src/font/*.c` 是 LVGL 字体 C 数组（约 5 MB 源码），由 `gui/tools/gen-fonts.sh`
在 host 上用 `lv_font_conv` 从以下字体生成，**不是**手工代码：

| 文件 | 上游字体 | 许可证 |
|---|---|---|
| `ui_font_cjk_{24,28}.c`、`ui_font_cjk_bold_{28,32,56}.c`、`ui_font_num_96.c`、`ui_font_kb_28.c` | Noto Sans CJK SC（Regular/Bold） | SIL Open Font License 1.1 |
| `ui_font_icon_{48,96}.c` | Material Icons（子集见 `gui/tools/icons.txt`） | Apache License 2.0 |

- 字体源文件（`.otf/.ttf`）不随仓库分发，由 `gui/tools/fetch-vendor.sh` 下载到
  `gui/vendor/downloads/`，或用 `gui/tools/gen-fonts.sh` 从本机 Noto CJK 字体生成。
- 修改 `gui/include/ui_strings.h` 等 UI 文案后需重新运行 `gui/tools/gen-fonts.sh`；
  该脚本会重写 `src/font/*.c` 与 `include/ui_icons.h`。
- 上述字体数据作为生成产物随本仓库按 MIT 分发，但字体本身仍受上游 OFL-1.1 /
  Apache-2.0 约束；再分发时请保留本说明与相应上游许可证文本。
