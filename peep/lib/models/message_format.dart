/// `*bold*`, `_italic_`, `~struck~` and `` `code` ``, but not inside words, so
/// that snake_case and 2*3*4 stay as typed.
final messageFormat = RegExp(
  r'(?<![\w*])\*(?!\s)([^*\n]+?)(?<!\s)\*(?![\w*])'
  r'|(?<!\w)_(?!\s)([^_\n]+?)(?<!\s)_(?!\w)'
  r'|(?<![\w~])~(?!\s)([^~\n]+?)(?<!\s)~(?![\w~])'
  r'|(?<![\w`])`([^`\n]+)`(?![\w`])',
);

/// The words alone, for previews that cannot show the formatting.
String withoutFormatting(String text) => text.replaceAllMapped(
  messageFormat,
  (match) => match[4] ?? withoutFormatting((match[1] ?? match[2] ?? match[3])!),
);
