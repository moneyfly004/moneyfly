import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

InputDecoration mfInput({
  String? hint,
  String? helper,
  String? errorText,
  Widget? suffixIcon,
  Widget? prefixIcon,
}) {
  OutlineInputBorder border(Color color, [double width = 1]) => OutlineInputBorder(
        borderRadius: BorderRadius.circular(kInputRadius),
        borderSide: BorderSide(color: color, width: width),
      );
  return InputDecoration(
    hintText: hint,
    helperText: helper,
    errorText: errorText,
    suffixIcon: suffixIcon,
    prefixIcon: prefixIcon,
    filled: true,
    fillColor: MFColors.card2,
    isDense: true,
    contentPadding: kInputPaddingDense,
    hintStyle: TextStyle(fontSize: kInputHintFontSize, color: MFColors.txt3),
    helperStyle: TextStyle(fontSize: 10.5, color: MFColors.txt3),
    errorStyle: TextStyle(fontSize: 11, color: MFColors.red),
    errorMaxLines: 2,
    enabledBorder: border(MFColors.line),
    focusedBorder: border(MFColors.brand, 1.4),
    disabledBorder: border(MFColors.line),
    errorBorder: border(MFColors.red, 1.2),
    focusedErrorBorder: border(MFColors.red, 1.4),
  );
}
