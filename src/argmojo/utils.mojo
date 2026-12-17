"""ANSI colour constants and small utility functions used by ArgMojo."""

from std.ffi import c_int, external_call
from std.os import getenv
from std.sys import CompilationTarget
from std.io import RawFileDescriptor

# ── ANSI colour codes ────────────────────────────────────────────────────────
comptime _RESET = "\x1b[0m"
comptime _BOLD_UL = "\x1b[1;4m"  # bold + underline (no colour)
comptime _UNDERLINE = "\x1b[4m"  # underline only (no bold, no colour)

# Bright foreground colours.
comptime _RED = "\x1b[91m"
comptime _GREEN = "\x1b[92m"
comptime _YELLOW = "\x1b[93m"
comptime _BLUE = "\x1b[94m"
comptime _MAGENTA = "\x1b[95m"
comptime _CYAN = "\x1b[96m"
comptime _WHITE = "\x1b[97m"
comptime _ORANGE = (  # dark yellow — renders as orange on most terminals
    "\x1b[33m"
)

# Bold foreground colours (for argparse-like detailed help coloring).
comptime _BOLD_GREEN = "\x1b[1;32m"
comptime _BOLD_CYAN = "\x1b[1;36m"
comptime _BOLD_YELLOW = "\x1b[1;33m"
comptime _BOLD_MAGENTA = "\x1b[1;35m"

# Default colours.
comptime _DEFAULT_HEADER_COLOR = _YELLOW
comptime _DEFAULT_ARGUMENT_COLOR = _MAGENTA
comptime _DEFAULT_WARN_COLOR = _ORANGE
comptime _DEFAULT_ERROR_COLOR = _RED

# Default colours for detailed help fields (argparse-like differentiation).
comptime _DEFAULT_PROGRAM_COLOR = _BOLD_MAGENTA
comptime _DEFAULT_SHORT_OPTION_COLOR = _BOLD_GREEN
comptime _DEFAULT_LONG_OPTION_COLOR = _BOLD_CYAN
comptime _DEFAULT_VALUE_COLOR = _BOLD_YELLOW
comptime _DEFAULT_POSITIONAL_COLOR = _BOLD_GREEN
comptime _DEFAULT_COMMAND_COLOR = _BOLD_CYAN

# ── Help formatting layout constants ─────────────────────────────────────────
# Aligned with Python argparse defaults (max_help_position=24, width=columns-2).
# INDENT + min(longest, OPT_WIDTH) + GAP gives a maximum description
# start column of 28, close to argparse's default of 24.
comptime _HELP_INDENT: Int = 2
comptime _HELP_OPT_WIDTH: Int = 24
comptime _HELP_GAP: Int = 2
comptime _HELP_TRAIL: Int = 2

# TIOCGWINSZ ioctl number (platform-specific).
comptime _TIOCGWINSZ_MACOS: Int = 0x40087468
comptime _TIOCGWINSZ_LINUX: Int = 0x5413


def _help_line_width() -> Int:
    """Returns the help line width used by the formatter.

    The terminal width comes from the ``COLUMNS`` environment variable when it
    holds a positive integer, otherwise from ``ioctl(TIOCGWINSZ)`` on stdout
    (fd 1).  A width that can be determined is clamped to ``[40, 120]`` and
    the function returns ``clamped_columns - 2`` (so detected widths produce
    values in ``[38, 118]``).  Otherwise it falls back to the fixed value
    ``80``.
    """
    var cols = _columns_from_env()
    if cols <= 0:
        cols = _terminal_columns()
    if cols > 0:
        var clamped = cols if cols >= 40 else 40
        if clamped > 120:
            clamped = 120
        return clamped - 2

    return 80  # ultimate fallback


def _columns_from_env() -> Int:
    """Returns ``$COLUMNS`` as an integer, or 0 if unset or not a number."""
    var text = getenv("COLUMNS", "")
    if text.byte_length() == 0:
        return 0
    try:
        return atol(text)
    except:
        return 0


def _terminal_columns() -> Int:
    """Returns the column count of the terminal on stdout, or 0 if unknown."""
    # struct winsize { unsigned short ws_row, ws_col, ws_xpixel, ws_ypixel; }
    # = 8 bytes total.  We only need ws_col (bytes 2-3).
    var buf = Array[UInt8, 8](fill=0)
    var ptr = Int(buf.unsafe_ptr())
    var rc: Int
    comptime if CompilationTarget.is_macos():
        # `ioctl` is variadic, and Apple's arm64 ABI passes variadic arguments
        # on the stack, where `external_call` (which only makes plain calls)
        # never puts the third argument.  The ninth integer argument is the
        # first one passed on the stack, so the pointer is repeated there.
        # On Intel Macs the pointer is read from the third register, which
        # this call sets as well, so the extra arguments are harmless.  The
        # check is not `is_apple_silicon()`: that tests the CPU model, and it
        # is false for a generic arm64 model, as on a virtual machine.
        rc = external_call[
            "ioctl", Int, Int, Int, Int, Int, Int, Int, Int, Int, Int
        ](1, _TIOCGWINSZ_MACOS, ptr, 0, 0, 0, 0, 0, ptr)
    else:
        rc = external_call["ioctl", Int, Int, Int, Int](
            1, _TIOCGWINSZ_LINUX, ptr
        )
    # `ioctl` returns a C int; only its low 32 bits are defined.
    if Int32(rc) != 0:
        return 0
    # ws_col is at offset 2 (little-endian unsigned short).
    return Int(buf[2]) | (Int(buf[3]) << 8)


# ── Utility functions ────────────────────────────────────────────────────────


def _is_wide_codepoint(codepoint: Int) -> Bool:
    """Returns True if the Unicode codepoint occupies two terminal columns.

    Covers CJK Unified Ideographs, CJK Compatibility Ideographs,
    CJK Extension blocks (A-J), Fullwidth Forms, and a selection of
    other commonly wide ranges (Hangul Syllables, CJK Symbols, etc.).
    """

    # Unicode East Asian Width W/F 範圍表（Unicode 16.0）
    # 相鄰區塊已合併以減少分支數（38 → 15）。
    #
    # ── 合併區 [0x2E80, 0x9FFF] ──────────────────────────────────────
    # [0x2E80,  0x2EFF]  # 中日韓漢字部首補充
    # [0x2F00,  0x2FDF]  # 康熙部首
    # [0x2FF0,  0x2FFF]  # 表意文字描述字符
    # [0x3000,  0x303F]  # 中日韓符號和標點
    # [0x3040,  0x309F]  # 平假名
    # [0x30A0,  0x30FF]  # 片假名
    # [0x3100,  0x312F]  # 注音符號
    # [0x3130,  0x318F]  # 諺文兼容字母
    # [0x3190,  0x319F]  # 漢文訓讀
    # [0x31A0,  0x31BF]  # 注音符號擴展
    # [0x31C0,  0x31EF]  # 中日韓筆畫
    # [0x31F0,  0x31FF]  # 片假名音標擴展
    # [0x3200,  0x32FF]  # 中日韓帶圈字符及月份
    # [0x3300,  0x33FF]  # 中日韓兼容字符
    # [0x3400,  0x4DBF]  # 中日韓統一表意文字擴展區A
    # [0x4DC0,  0x4DFF]  # 易經六十四卦
    # [0x4E00,  0x9FFF]  # 中日韓統一表意文字
    #
    # ── 合併區 [0xE000, 0xFAFF] ──────────────────────────────────────
    # [0xE000,  0xF8FF]  # 私用區（宇浩字根在此區，EAW=A）
    # [0xF900,  0xFAFF]  # 中日韓兼容表意文字
    #
    # ── 合併區 [0x16FE0, 0x18D7F] ────────────────────────────────────
    # [0x16FE0, 0x16FFF] # 表意文字符號和標點
    # [0x17000, 0x187FF] # 西夏文
    # [0x18800, 0x18AFF] # 西夏文部件
    # [0x18B00, 0x18CFF] # 契丹小字
    # [0x18D00, 0x18D7F] # 西夏文補充
    #
    # ── 合併區 [0x1B000, 0x1B16F] ────────────────────────────────────
    # [0x1B000, 0x1B0FF] # 補充假名
    # [0x1B100, 0x1B12F] # 假名擴展
    # [0x1B130, 0x1B16F] # 小型假名擴展
    #
    # ── 獨立區 ────────────────────────────────────────────────────────
    # [0x1100,  0x115F]  # 諺文字母初聲
    # [0xA960,  0xA97C]  # 諺文字母擴展A
    # [0xAC00,  0xD7AF]  # 韓文音節
    # [0xFE30,  0xFE4F]  # 中日韓兼容形式
    # [0xFF01,  0xFF60]  # 全形ASCII和標點
    # [0xFFE0,  0xFFE6]  # 全形特殊符號
    # [0x1D300, 0x1D35F] # 太玄經卦爻
    # [0x1F200, 0x1F2FF] # 帶圈表意文字補充
    # [0x20000, 0x2EE5F] # 中日韓統一表意文字擴展區BCDEFI
    # [0x2F800, 0x2FA1F] # 中日韓兼容表意文字補充
    # [0x30000, 0x3347F] # 中日韓統一表意文字擴展區GHJ
    #
    # ── 已排除（EAW ≠ W/F）───────────────────────────────────────────
    # [0x1160,  0x11FF]  # 諺文字母中聲/終聲 — EAW=N
    # [0x2600,  0x26FF]  # 雜項符號 — 多數 EAW=N
    # [0xD7B0,  0xD7FF]  # 諺文字母擴展B — EAW=N
    # [0x1F000, 0x1F02F] # 麻將牌 — 僅 U+1F004 為 W
    # [0x1FA00, 0x1FA6F] # 棋類符號 — EAW=N

    # Fast path: ASCII and Latin/Greek/Cyrillic/Arabic etc.
    if codepoint < 0x1100:
        return False
    # Fast path: above all known wide ranges.
    if codepoint > 0x3347F:
        return False

    # ── BMP: U+0000 – U+FFFF ────────────────────────────────────────
    if codepoint <= 0xFFFF:
        # CJK 大區（17 個相鄰區塊合併）
        if codepoint >= 0x2E80 and codepoint <= 0x9FFF:
            return True
        # 韓文音節
        if codepoint >= 0xAC00 and codepoint <= 0xD7AF:
            return True
        # 私用區 + 中日韓兼容表意文字
        if codepoint >= 0xE000 and codepoint <= 0xFAFF:
            return True
        # 全形 ASCII 和標點
        if codepoint >= 0xFF01 and codepoint <= 0xFF60:
            return True
        # 諺文字母擴展A
        if codepoint >= 0xA960 and codepoint <= 0xA97C:
            return True
        # 全形特殊符號
        if codepoint >= 0xFFE0 and codepoint <= 0xFFE6:
            return True
        # 中日韓兼容形式
        if codepoint >= 0xFE30 and codepoint <= 0xFE4F:
            return True
        # 諺文字母初聲（0x1100 ≤ cp guaranteed by early exit）
        return codepoint <= 0x115F

    # ── SMP/SIP/TIP: U+10000+ ───────────────────────────────────────
    # CJK 統一漢字擴展 BCDEFI
    if codepoint >= 0x20000 and codepoint <= 0x2EE5F:
        return True
    # CJK 統一漢字擴展 GHJ（≤ 0x3347F guaranteed by early exit）
    if codepoint >= 0x30000:
        return True
    # 表意符號 + 西夏文 + 西夏部件 + 契丹小字 + 西夏補充
    if codepoint >= 0x16FE0 and codepoint <= 0x18D7F:
        return True
    # 假名補充 + 假名擴展 + 小型假名擴展
    if codepoint >= 0x1B000 and codepoint <= 0x1B16F:
        return True
    # CJK 兼容表意文字補充
    if codepoint >= 0x2F800 and codepoint <= 0x2FA1F:
        return True
    # 帶圈表意文字補充
    if codepoint >= 0x1F200 and codepoint <= 0x1F2FF:
        return True
    # 太玄經卦爻
    if codepoint >= 0x1D300 and codepoint <= 0x1D35F:
        return True
    return False


def _display_width(s: String) -> Int:
    """Returns the terminal display width of a string.

    CJK characters and fullwidth forms count as 2 columns each.  ANSI
    escape sequences (e.g. colour codes) are skipped and contribute 0.
    All other visible characters count as 1.  This function is used by
    the help formatter to align columns correctly with mixed CJK/ASCII
    text.

    Args:
        s: The string to measure.

    Returns:
        The number of terminal columns the string would occupy.
    """
    var width = 0
    var in_ansi = False
    var saw_esc = False
    for cp in s.codepoints():
        var val = Int(cp)
        if saw_esc:
            saw_esc = False
            if val == 0x5B:  # '[' — start of CSI sequence
                in_ansi = True
                continue
            # Not a CSI introducer: treat this codepoint normally.
        if in_ansi:
            if val >= 0x40 and val <= 0x7E:  # CSI final byte
                in_ansi = False
            continue
        if val == 0x1B:  # ESC
            saw_esc = True
            continue
        if _is_wide_codepoint(val):
            width += 2
        else:
            width += 1
    return width


def _wrap_text_at(text: String, max_width: Int) -> String:
    """Word-wrap plain text so no line exceeds *max_width* columns.

    Splits on whitespace; preserves explicit ``\\n`` line breaks.

    Args:
        text: The text to wrap.
        max_width: Maximum terminal columns per line.

    Returns:
        The wrapped text string.
    """
    if not text:
        return ""
    var result = String("")
    var paragraphs = text.split("\n")
    for pi in range(len(paragraphs)):
        if pi > 0:
            result += "\n"
        var paragraph = String(paragraphs[pi])
        var words = paragraph.split(" ")
        var current_width = 0
        var first_word = True
        for wi in range(len(words)):
            var word = String(words[wi])
            if not word:
                continue
            var ww = _display_width(word)
            if first_word:
                result += word
                current_width = ww
                first_word = False
            elif current_width + 1 + ww <= max_width:
                result += " " + word
                current_width += 1 + ww
            else:
                result += "\n" + word
                current_width = ww
    return result


def _wrap_description(text: String, desc_width: Int, align_col: Int) -> String:
    """Word-wrap a description for the two-column help layout.

    Handles explicit ``\\n`` in *text* as forced line breaks.  Each
    continuation line is indented to *align_col* columns.

    Args:
        text: The description text (may contain newlines).
        desc_width: Maximum width for description text.
        align_col: Column position where description starts.

    Returns:
        The wrapped description.  The first segment has **no** leading
        indent (the caller positions it); continuation lines begin with
        *align_col* spaces.
    """
    if not text:
        return ""
    var align = String("")
    for _ in range(align_col):
        align += " "
    var result = String("")
    var paragraphs = text.split("\n")
    for pi in range(len(paragraphs)):
        if pi > 0:
            result += "\n" + align
        var paragraph = String(paragraphs[pi])
        var words = paragraph.split(" ")
        var current_width = 0
        var first_word = True
        for wi in range(len(words)):
            var word = String(words[wi])
            if not word:
                continue
            var ww = _display_width(word)
            if first_word:
                result += word
                current_width = ww
                first_word = False
            elif current_width + 1 + ww <= desc_width:
                result += " " + word
                current_width += 1 + ww
            else:
                result += "\n" + align + word
                current_width = ww
    return result


def _section_desc_layout(
    plains: List[String],
    indices: List[Int],
    line_width: Int = 0,
) -> Tuple[Int, Int]:
    """Compute description start column and width for a help section.

    Finds the longest option in the section (by display width, minus
    indent).  The option column is capped at ``_HELP_OPT_WIDTH``.

    Args:
        plains: All plain-text option strings in the parent list.
        indices: Indices into *plains* that belong to this section.
        line_width: Total line width (0 = auto-detect via terminal).

    Returns:
        A tuple ``(desc_start, desc_width)``.
    """
    var w_line = line_width if line_width > 0 else _help_line_width()
    var mx: Int = 0
    for i in range(len(indices)):
        var w = _display_width(plains[indices[i]]) - _HELP_INDENT
        if w > mx:
            mx = w
    var capped = mx if mx <= _HELP_OPT_WIDTH else _HELP_OPT_WIDTH
    var desc_start = _HELP_INDENT + capped + _HELP_GAP
    var desc_width = w_line - desc_start - _HELP_TRAIL
    return (desc_start, desc_width)


def _format_two_column_line(
    colored: String,
    plain: String,
    help_text: String,
    desc_start: Int,
    desc_width: Int,
) -> String:
    """Format a single two-column help line.

    If the option text (after indent) exceeds the section's effective
    option column, the description is placed on the next line, aligned
    at *desc_start*.

    Args:
        colored: The option text with ANSI colour codes.
        plain: The option text without colour (for width measurement).
        help_text: The description text.
        desc_start: Column where descriptions begin.
        desc_width: Maximum width for the description.

    Returns:
        One or more lines of formatted text (no trailing newline).
    """
    var line = colored

    if not help_text:
        return line

    var wrapped_desc = _wrap_description(help_text, desc_width, desc_start)
    var plain_width = _display_width(plain)

    if desc_start - plain_width < _HELP_GAP:
        # Option overflows — description on next line.
        var align = String("")
        for _ in range(desc_start):
            align += " "
        line += "\n" + align + wrapped_desc
    else:
        # Pad to description start position.
        var padding = desc_start - plain_width
        for _ in range(padding):
            line += " "
        line += wrapped_desc

    return line


# ── ASCII byte constants ────────────────────────────────────────────────────
# Used by the byte-scanning helpers below.  Writing the byte value directly
# avoids the one-byte `String` slices that the character-oriented versions of
# these functions used to build, which are what made them expensive to
# compile (see the note in `_looks_like_number`).
comptime _BYTE_ZERO: UInt8 = 0x30  # '0'
comptime _BYTE_NINE: UInt8 = 0x39  # '9'
comptime _BYTE_MINUS: UInt8 = 0x2D  # '-'
comptime _BYTE_PLUS: UInt8 = 0x2B  # '+'
comptime _BYTE_DOT: UInt8 = 0x2E  # '.'
comptime _BYTE_LOWER_E: UInt8 = 0x65  # 'e'
comptime _BYTE_UPPER_E: UInt8 = 0x45  # 'E'


def _is_digit_byte(b: UInt8) -> Bool:
    """Returns True if byte *b* is an ASCII digit.

    Args:
        b: The byte to test.

    Returns:
        True when the byte is in the range ``'0'`` to ``'9'``.
    """
    return b >= _BYTE_ZERO and b <= _BYTE_NINE


def _char_byte_len(s: String, start: Int) -> Int:
    """Returns the byte length of the UTF-8 character at byte *start* of *s*.

    Slicing a ``String`` at a byte that is not a character boundary aborts the
    program, so code that walks a token character by character (short-option
    clusters, for example) must step by this length rather than by one byte.

    Args:
        s: The string to inspect.
        start: Byte index of the character's first byte.

    Returns:
        1 to 4, never past the end of *s*.
    """
    var lead = s.as_bytes()[start]
    var n = 1
    if lead >= 0xF0:
        n = 4
    elif lead >= 0xE0:
        n = 3
    elif lead >= 0xC0:
        n = 2
    return min(n, s.byte_length() - start)


def _looks_like_number(token: String) -> Bool:
    """Returns True if *token* is a negative-number literal.

    Recognises the forms ``-N``, ``-N.N``, ``-.N``, ``-NeX``, ``-N.NeX``,
    ``-N.NEX``, ``-.NE+X``, and the corresponding ``-Ne+X``, ``-Ne-X``,
    ``-NE+X``, ``-NE-X`` variants.
    """
    # [Mojo Miji]
    # This walks raw bytes rather than one-byte string slices.  Every
    # `token[byte=j:j+1] >= "0"` writes out a whole string comparison that
    # the compiler then inlines; there are ~30 of them here, and they cost
    # more compile time than the rest of the parser put together.  Comparing
    # `UInt8` against a byte constant is a single machine instruction, and it
    # is equally correct: all the characters matched below are ASCII, and a
    # UTF-8 continuation byte is always >= 0x80 so it can never be mistaken
    # for one of them.
    var bytes = token.as_bytes()
    var n = len(bytes)
    if n < 2 or bytes[0] != _BYTE_MINUS:
        return False
    var j = 1
    # Optional leading '.' after minus (e.g. -.5).
    if bytes[j] == _BYTE_DOT:
        j += 1
        if j >= n or not _is_digit_byte(bytes[j]):
            return False
    elif not _is_digit_byte(bytes[j]):
        return False
    # Integer digits.
    while j < n and _is_digit_byte(bytes[j]):
        j += 1
    # Optional fractional part.
    if j < n and bytes[j] == _BYTE_DOT:
        j += 1
        while j < n and _is_digit_byte(bytes[j]):
            j += 1
    # Optional exponent.
    if j < n and (bytes[j] == _BYTE_LOWER_E or bytes[j] == _BYTE_UPPER_E):
        j += 1
        if j < n and (bytes[j] == _BYTE_PLUS or bytes[j] == _BYTE_MINUS):
            j += 1
        if j >= n or not _is_digit_byte(bytes[j]):
            return False
        while j < n and _is_digit_byte(bytes[j]):
            j += 1
    return j == n


def _is_bool_literal(text: String) -> Bool:
    """Returns True if *text* spells out a boolean value.

    Accepted (case-insensitive): ``true``/``false``, ``1``/``0``,
    ``yes``/``no``, ``on``/``off``.  Used to validate the default value of a
    flag argument at registration time.
    """
    var lower = text.lower()
    return (
        lower == "true"
        or lower == "false"
        or lower == "1"
        or lower == "0"
        or lower == "yes"
        or lower == "no"
        or lower == "on"
        or lower == "off"
    )


def _parse_bool_literal(text: String) -> Bool:
    """Returns the boolean meaning of *text*.

    Only the true-ish spellings are listed; everything else is False.  Call
    ``_is_bool_literal`` first if the input has not been validated yet.
    """
    var lower = text.lower()
    return lower == "true" or lower == "1" or lower == "yes" or lower == "on"


def _is_ascii_digit(ch: String) -> Bool:
    """Returns True if *ch* is a single ASCII digit character ('0'-'9')."""
    return ch >= "0" and ch <= "9"


def _resolve_color[name: StringLiteral]() -> String:
    """Maps a user-facing colour name to its ANSI code at compile time.

    Accepted names (uppercase only): RED, GREEN, YELLOW, BLUE,
    MAGENTA, PINK (alias for MAGENTA), CYAN, WHITE, ORANGE.

    Parameters:
        name: The colour name (must be one of the accepted names).

    Returns:
        The ANSI escape code for the colour.
    """
    comptime assert (
        name == "RED"
        or name == "GREEN"
        or name == "YELLOW"
        or name == "BLUE"
        or name == "MAGENTA"
        or name == "PINK"
        or name == "CYAN"
        or name == "WHITE"
        or name == "ORANGE"
    ), (
        "Unknown colour '"
        + name
        + "'. Choose from: RED, GREEN, YELLOW, BLUE, MAGENTA, PINK,"
        " CYAN, WHITE, ORANGE"
    )

    comptime if name == "RED":
        return _RED
    elif name == "GREEN":
        return _GREEN
    elif name == "YELLOW":
        return _YELLOW
    elif name == "BLUE":
        return _BLUE
    elif name == "MAGENTA" or name == "PINK":
        return _MAGENTA
    elif name == "CYAN":
        return _CYAN
    elif name == "WHITE":
        return _WHITE
    else:  # ORANGE
        return _ORANGE


def _levenshtein(a: String, b: String) -> Int:
    """Returns the Levenshtein edit distance between two strings.

    The classic dynamic-programming algorithm, O(m*n) time and O(min(m,n))
    space (only the previous row is kept).
    """
    # Compare raw bytes: the inner loop runs m*n times, and a one-byte
    # string slice there expands into a full string comparison both at
    # runtime and in the emitted code.
    var ab = a.as_bytes()
    var bb = b.as_bytes()
    var m = len(ab)
    var n = len(bb)
    if m == 0:
        return n
    if n == 0:
        return m
    # Ensure the shorter string is used for the column dimension.
    if m < n:
        return _levenshtein(b, a)
    # prev holds the previous row of the DP matrix.
    var prev = List[Int]()
    for j in range(n + 1):
        prev.append(j)
    var curr = List[Int]()
    for _ in range(n + 1):
        curr.append(0)
    for i in range(1, m + 1):
        curr[0] = i
        for j in range(1, n + 1):
            var cost = 0 if ab[i - 1] == bb[j - 1] else 1
            var ins = prev[j] + 1
            var dele = curr[j - 1] + 1
            var sub = prev[j - 1] + cost
            # min of three
            var best = ins
            if dele < best:
                best = dele
            if sub < best:
                best = sub
            curr[j] = best
        # Swap rows.
        for j in range(n + 1):
            var tmp = prev[j]
            prev[j] = curr[j]
            curr[j] = tmp
    return prev[n]


def _suggest_similar(input: String, candidates: List[String]) -> String:
    """Returns a 'Did you mean ...?' hint for the closest candidate.

    Uses Levenshtein distance with a threshold of ``max(len(input)/2, 2)``.
    If no candidate is close enough, returns an empty string.

    Args:
        input: The unrecognised token the user typed.
        candidates: Valid option / subcommand names to compare against.

    Returns:
        A non-empty hint string such as ``". Did you mean '--verbose'?"``
        or ``""`` when there is no good match.
    """
    if len(candidates) == 0:
        return ""
    var best_dist = input.byte_length() + 1
    var best_name = String("")
    var threshold = input.byte_length() // 2
    if threshold < 2:
        threshold = 2
    for i in range(len(candidates)):
        var d = _levenshtein(input, candidates[i])
        if d < best_dist:
            best_dist = d
            best_name = candidates[i]
    if best_dist <= threshold:
        return best_name
    return ""


def _has_fullwidth_chars(token: String) -> Bool:
    """Returns True if *token* contains any fullwidth ASCII character.

    Checks for fullwidth ASCII ``U+FF01``–``U+FF5E`` and fullwidth space
    ``U+3000``.  Used to decide whether to attempt auto-correction.
    """
    for cp in token.codepoints():
        var val = Int(cp)
        if (val >= 0xFF01 and val <= 0xFF5E) or val == 0x3000:
            return True
    return False


def _fullwidth_to_halfwidth(token: String) -> String:
    """Converts fullwidth ASCII characters to their halfwidth equivalents.

    Fullwidth ASCII range ``U+FF01``–``U+FF5E`` is mapped to
    ``U+0021``–``U+007E`` by subtracting ``0xFEE0``.

    Fullwidth spaces (``U+3000``) are converted to regular spaces
    (``U+0020``).

    Characters outside these ranges are left unchanged.
    """
    var result = String("")
    for cp in token.codepoints():
        var val = Int(cp)
        if val >= 0xFF01 and val <= 0xFF5E:
            result += chr(val - 0xFEE0)
        elif val == 0x3000:
            result += " "
        else:
            result += chr(val)
    return result


def _split_on_fullwidth_spaces(token: String) -> List[String]:
    """Splits a token on fullwidth spaces (``U+3000``) after fullwidth correction.

    After converting fullwidth ASCII to halfwidth, embedded fullwidth
    spaces become regular spaces.  This function splits the corrected
    token on space boundaries and returns the non-empty parts.

    Args:
        token: The token to split.

    Returns:
        A list of non-empty, fullwidth-corrected substrings. If no
        fullwidth spaces are present, the list contains the corrected
        token as a single element.
    """
    var converted = _fullwidth_to_halfwidth(token)
    var parts = converted.split(" ")
    var result = List[String]()
    for k in range(len(parts)):
        var part = String(String(parts[k]).strip())
        if part.byte_length() > 0:
            result.append(part)
    return result^


def _correct_cjk_punctuation(token: String) -> String:
    """Replaces common CJK punctuation with ASCII equivalents.

    This handles characters outside the fullwidth ASCII range
    (``U+FF01``–``U+FF5E``) that CJK users may accidentally type:

    - ``U+2014`` EM DASH (——) → ``U+002D`` HYPHEN-MINUS (-)

    Used as a pre-Levenshtein error recovery step: when an unknown
    option is encountered, try this substitution before computing
    edit distance.

    Args:
        token: The token to correct.

    Returns:
        The token with CJK punctuation replaced by ASCII equivalents.
    """
    var result = String("")
    for cp in token.codepoints():
        var val = Int(cp)
        if val == 0x2014:  # EM DASH → hyphen-minus
            result += "-"
        else:
            result += chr(val)
    return result


# ── Terminal echo control (POSIX) ────────────────────────────────────────────
# Used by .password() to suppress typed characters during interactive
# prompting.  These wrap tcgetattr(3) / tcsetattr(3) via external_call.
#
# The termios struct is represented as a flat List[UInt32] buffer large
# enough to hold the platform's struct (see _TERMIOS_BUF_LEN below).  The
# c_lflag field (type tcflag_t) does not have the same layout everywhere:
#   - macOS arm64: tcflag_t = unsigned long (8 bytes) → c_lflag at byte 24
#                  → UInt32 index 6
#   - Linux x86-64: tcflag_t = unsigned int (4 bytes) → c_lflag at byte 12
#                   → UInt32 index 3
# The helper _lflag_offset() inspects the buffer and picks the correct
# index by finding which word has the ECHO bit set.
#
# ECHO is 0x8, TCSANOW is 0.  If tcgetattr(3) fails (e.g. stdin is not a
# terminal), _read_password() applies no changes and falls back to normal
# (visible) input.  _restore_echo() returns False if it cannot restore the
# saved settings.

comptime _TERMIOS_BUF_LEN = 24  # 24 × UInt32 = 96 bytes ≥ sizeof(struct termios)
# The buffer is a fixed-size `Array`, so it lives inline on the stack and
# costs no heap allocation on the interactive-prompt path.
comptime _TermiosBuf = Array[UInt32, _TERMIOS_BUF_LEN]
# c_lflag UInt32 offset varies by platform (see _lflag_offset below).
comptime _ECHO: UInt32 = 0x00000008
comptime _TCSANOW = 0


@always_inline
def _lflag_offset(buf: Array[UInt32, _TERMIOS_BUF_LEN]) -> Int:
    """Returns the UInt32 index of c_lflag in a tcgetattr buffer.

    On macOS (tcflag_t = 8 bytes), c_lflag is at UInt32 offset 6.
    On Linux (tcflag_t = 4 bytes), c_lflag is at UInt32 offset 3.
    Detects the layout by checking which word has the ECHO bit set.
    Returns -1 if the layout cannot be determined safely (e.g. ECHO
    is already disabled in both candidate positions).
    """
    var has_echo_6 = (buf[6] & _ECHO) != 0
    var has_echo_3 = (buf[3] & _ECHO) != 0
    if has_echo_6 and not has_echo_3:
        return 6
    if has_echo_3 and not has_echo_6:
        return 3
    # Both or neither have ECHO set — cannot reliably determine layout.
    return -1


def _restore_echo(var saved: Optional[_TermiosBuf]) -> Bool:
    """Restores terminal echo on stdin.

    Restores the original termios settings saved by ``_read_password``.
    Returns ``True`` on success.
    """
    if not saved:
        return True
    var buf = saved.take()
    var ptr = buf.unsafe_ptr()
    var rc = external_call["tcsetattr", Int, Int, Int, Int](
        0, _TCSANOW, Int(ptr)
    )
    # Keep buf alive until tcsetattr has finished reading from it.
    # Without this, the compiler may destroy buf (invalidating the
    # pointer) before tcsetattr copies the data into kernel space.
    _ = buf^
    return rc == 0


# ── ICANON bitmask (platform-dependent) ─────────────────────────────────────
# macOS: ICANON = 0x100 (bit 8 of c_lflag)
# Linux: ICANON = 0x002 (bit 1 of c_lflag)
# We pick the right constant at runtime based on the c_lflag offset
# detected by _lflag_offset().
comptime _ICANON_MACOS: UInt32 = 0x00000100
comptime _ICANON_LINUX: UInt32 = 0x00000002

# ── ISIG bitmask (platform-dependent) ───────────────────────────────────────
# macOS: ISIG = 0x080 (bit 7 of c_lflag)
# Linux: ISIG = 0x001 (bit 0 of c_lflag)
comptime _ISIG_MACOS: UInt32 = 0x00000080
comptime _ISIG_LINUX: UInt32 = 0x00000001


def _stdin_is_open() -> Bool:
    """Returns True if file descriptor 0 is open.

    Up to Mojo v1.2.0 the standard library's ``input()`` crashed instead of
    raising when stdin had been closed (``prog <&-``). Prompts still check
    this first and treat a closed stdin like end of input.
    """
    comptime _F_GETFD = 1  # same value on macOS and Linux
    var rc = external_call["fcntl", Int, Int, Int](0, _F_GETFD)
    return Int32(rc) != -1


def _read_stdin_byte(mut one: Array[UInt8, 1]) -> Int:
    """Reads one byte from stdin into *one*.

    Goes through the standard library's ``RawFileDescriptor`` rather than
    declaring ``read`` with ``external_call``: since Mojo v1.2 the standard
    library declares ``read`` itself, and a second declaration with a
    different signature makes any program that also uses std's file I/O
    fail to lower.

    Returns:
        The number of bytes read: 1 on success, 0 on EOF, -1 on error.
    """
    try:
        var fd = RawFileDescriptor(c_int(0))
        return fd.read_bytes(Span(one))
    except:
        return -1


def _read_password(msg: String, show_asterisk: Bool) raises -> String:
    """Reads a password interactively without echoing it.

    Disables ECHO, ICANON, and ISIG in terminal settings so that each
    byte is delivered immediately and without echo, and interrupt
    signals (such as Ctrl-C) are read as raw bytes rather than
    generating signals, which would end the program with echo still
    off.  With *show_asterisk*, a ``*`` is written to stderr for every
    printable byte.  Backspace erases the last character.  Enter
    (LF/CR) finishes input.

    Prompt and feedback are written to stderr (unbuffered), following
    the convention used by ``sudo``, ``ssh``, and similar tools.

    Falls back to plain ``input()`` (visible) when stdin is not a
    terminal or the termios layout cannot be determined.

    Raises on Ctrl-C, Ctrl-D (EOF), or read error after restoring
    the terminal to its original settings.  The exception message
    distinguishes the cause:
    - ``"password input cancelled"`` for Ctrl-C
    - ``"password input EOF"`` for Ctrl-D / EOF
    - ``"password input read error"`` for a read(2) failure

    Multi-byte UTF-8 passphrases are read correctly: the bytes are
    collected as typed and decoded once at the end, and Backspace removes
    a whole character.  Only the *echo* is per-byte: a two-byte character
    prints two ``*``.

    The collected bytes are overwritten with zeros before this function
    returns, so the plaintext does not linger in the freed buffer.  The
    returned ``String`` is of course still plaintext and is the caller's
    responsibility.

    Args:
        msg: The prompt to print.
        show_asterisk: Echo ``*`` for each byte typed.

    Returns:
        The password as typed.
    """
    from std.sys import stderr

    # The prompt is printed only once the terminal is in raw mode.
    # A key typed as soon as the prompt appears could otherwise reach
    # the terminal while ISIG is still on, and Ctrl-C would kill the
    # program instead of cancelling the prompt.

    # ── tcgetattr — save original terminal settings ──────────────
    var buf = _TermiosBuf(fill=0)
    var ptr = buf.unsafe_ptr()
    var rc = external_call["tcgetattr", Int, Int, Int](0, Int(ptr))
    if rc != 0:
        # Not a terminal — fall back to regular input.
        # Let input() raise on EOF so the caller can stop prompting.
        print(msg, end="", file=stderr)
        return input()

    var saved = buf.copy()
    var offset = _lflag_offset(buf)
    if offset < 0:
        print(msg, end="", file=stderr)
        return input()

    # ── Disable ECHO + ICANON + ISIG ─────────────────────────────
    var icanon: UInt32
    var isig: UInt32
    if offset == 6:  # macOS
        icanon = _ICANON_MACOS
        isig = _ISIG_MACOS
    else:  # Linux
        icanon = _ICANON_LINUX
        isig = _ISIG_LINUX
    buf[offset] = buf[offset] & ~_ECHO & ~icanon & ~isig
    ptr = buf.unsafe_ptr()
    rc = external_call["tcsetattr", Int, Int, Int, Int](0, _TCSANOW, Int(ptr))
    _ = buf^
    if rc != 0:
        _ = _restore_echo(saved^)
        print(msg, end="", file=stderr)
        return input()

    print(msg, end="", file=stderr)

    # ── Read one byte at a time ──────────────────────────────────
    var password = List[UInt8]()
    var one = Array[UInt8, 1](fill=0)
    var cancelled = False
    var cancel_reason = String()

    while True:
        var n = _read_stdin_byte(one)
        if n <= 0:
            cancelled = True
            if n == 0:
                cancel_reason = "password input EOF"
            else:
                cancel_reason = "password input read error"
            break
        var ch = one[0]
        if ch == 10 or ch == 13:  # Enter (LF / CR)
            break
        elif ch == 127 or ch == 8:  # Backspace / Delete
            # Remove one whole UTF-8 character: its continuation bytes
            # (0b10xxxxxx), then its lead byte.
            var removed = 0
            while (
                len(password) > 0
                and (password[len(password) - 1] & 0xC0) == 0x80
            ):
                _ = password.pop()
                removed += 1
            if len(password) > 0:
                _ = password.pop()
                removed += 1
            if show_asterisk:
                # Erase one asterisk per byte: back, overwrite space, back.
                for _ in range(removed):
                    print("\x08 \x08", end="", file=stderr)
        elif ch == 3:  # Ctrl-C — cancel
            cancelled = True
            cancel_reason = "password input cancelled"
            break
        elif ch == 4:  # Ctrl-D — EOF
            cancelled = True
            cancel_reason = "password input EOF"
            break
        elif ch == 27:  # ESC — start of escape sequence (e.g. arrow keys)
            # Consume remaining bytes of the sequence so they don't
            # pollute the password buffer.  Typical sequences are
            # 2-3 bytes (e.g. ESC [ A), but we read up to 8 to be safe.
            var discard_count = 0
            while discard_count < 8:
                var n2 = _read_stdin_byte(one)
                if n2 <= 0:
                    break
                # Stop after the terminating letter of a CSI sequence.
                var esc_ch = one[0]
                discard_count += 1
                if esc_ch >= 64 and esc_ch <= 126:  # '@' .. '~'
                    break
            continue
        elif ch >= 32:  # Printable byte
            password.append(ch)
            if show_asterisk:
                print("*", end="", file=stderr)

    # ── Always restore terminal before returning or raising ──────
    print(file=stderr)
    _ = _restore_echo(saved^)

    if cancelled:
        raise cancel_reason

    # Decode the collected bytes as UTF-8 in one step.  Going byte by byte
    # through `chr()` would treat each byte as a code point and re-encode
    # it, turning a typed "é" (0xC3 0xA9) into "Ã©" (0xC3 0x83 0xC2 0xA9).
    # `from_utf8` validates; a terminal in a UTF-8 locale always satisfies
    # it, but a raw byte sequence that does not is reported rather than
    # silently mangled.
    var result = String()
    var decode_failed = False
    try:
        result = String(from_utf8=Span(password))
    except:
        decode_failed = True

    # Wipe the plaintext bytes before the buffer is freed — on the error
    # path too, which is why this is not simply written after the decode.
    for i in range(len(password)):
        password[i] = 0
    one[0] = 0

    if decode_failed:
        raise Error("password input is not valid UTF-8")

    return result^
