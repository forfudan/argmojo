"""Defines a CLI command and performs argument parsing."""

from std.os import getenv
from std.os.path import exists as _path_exists
from std.sys import argv, exit, stderr

from .argument import Argument
from .parse_result import ParseResult
from .utils import (
    _RESET,
    _BOLD_UL,
    _BOLD_YELLOW,
    _char_byte_len,
    _UNDERLINE,
    _DEFAULT_HEADER_COLOR,
    _DEFAULT_ARGUMENT_COLOR,
    _DEFAULT_WARN_COLOR,
    _DEFAULT_ERROR_COLOR,
    _DEFAULT_PROGRAM_COLOR,
    _DEFAULT_SHORT_OPTION_COLOR,
    _DEFAULT_LONG_OPTION_COLOR,
    _DEFAULT_VALUE_COLOR,
    _DEFAULT_POSITIONAL_COLOR,
    _DEFAULT_COMMAND_COLOR,
    _help_line_width,
    _HELP_INDENT,
    _HELP_OPT_WIDTH,
    _HELP_GAP,
    _HELP_TRAIL,
    _correct_cjk_punctuation,
    _display_width,
    _format_two_column_line,
    _read_password,
    _stdin_is_open,
    _fullwidth_to_halfwidth,
    _has_fullwidth_chars,
    _is_bool_literal,
    _looks_like_number,
    _parse_bool_literal,
    _resolve_color,
    _section_desc_layout,
    _split_on_fullwidth_spaces,
    _suggest_similar,
    _wrap_text_at,
)


# ---------- module-level file reader (workaround for Mojo compiler issue) ----
# Placing `open()` inside a method of a struct that contains `List[Self]` causes
# the compiler to deadlock when built with `-D ASSERT=warn` or `-D ASSERT=all`.
# Moving the I/O into a free function avoids the trigger.  Up to Mojo v1.1.0
# the call from parse_arguments() still hung the compiler, so response files
# were disabled; the deadlock no longer reproduces on Mojo v1.2.0.
def _read_file_content(filepath: String) raises -> String:
    """Reads and returns the entire contents of *filepath*."""
    with open(filepath, "r") as f:
        return f.read()


def _expand_response_files(
    raw_tokens: List[String],
    prefix: String,
    max_depth: Int,
    command_name: String,
) raises -> List[String]:
    """Expands response-file tokens in the argument list.

    Free function (not a Command method) to work around a Mojo compiler
    deadlock when `open()` or complex I/O appears inside a method of a
    struct that contains `List[Self]` and is compiled with
    `-D ASSERT=all`.
    """
    var expanded = List[String]()
    var plen = prefix.byte_length()

    for idx in range(len(raw_tokens)):
        var token = raw_tokens[idx]

        # Preserve argv[0] (program name) verbatim — never expand it.
        if idx == 0:
            expanded.append(token)
            continue

        # Check for escape: doubled prefix → literal.
        if token.startswith(prefix + prefix):
            expanded.append(String(token[byte=plen:]))
            continue

        if token.byte_length() > plen and token.startswith(prefix):
            var filepath = String(token[byte=plen:])
            _read_response_file(
                filepath, expanded, 0, prefix, max_depth, command_name
            )
        else:
            expanded.append(token)
    return expanded^


def _read_response_file(
    filepath: String,
    mut out_arguments: List[String],
    depth: Int,
    prefix: String,
    max_depth: Int,
    command_name: String,
) raises:
    """Reads a single response file and appends its arguments.

    Free function (not a Command method) — see `_expand_response_files`
    docstring for rationale.
    """
    if depth >= max_depth:
        var msg = String(
            "Response file nesting too deep (max ",
            String(max_depth),
            "): ",
            filepath,
        )
        print("error: " + command_name + ": " + msg, file=stderr)
        raise Error(msg)

    if not _path_exists(filepath):
        var msg = "Response file not found: " + filepath
        print("error: " + command_name + ": " + msg, file=stderr)
        raise Error(msg)

    var plen = prefix.byte_length()
    var content: String
    try:
        content = _read_file_content(filepath)
    except e:
        # For example a directory, no permission, or (since Mojo v1.3.0)
        # bytes that are not valid UTF-8.
        var msg = String("Cannot read response file ", filepath, ": ", e)
        print("error: " + command_name + ": " + msg, file=stderr)
        raise Error(msg)

    var lines = content.split("\n")
    for li in range(len(lines)):
        var line = String(String(lines[li]).strip())

        if line.byte_length() == 0 or line.startswith("#"):
            continue

        # Escape: doubled prefix → literal.
        if line.startswith(prefix + prefix):
            out_arguments.append(String(line[byte=plen:]))
            continue

        # Recursive response file.
        if line.byte_length() > plen and line.startswith(prefix):
            var nested_path = String(line[byte=plen:])
            _read_response_file(
                nested_path,
                out_arguments,
                depth + 1,
                prefix,
                max_depth,
                command_name,
            )
        else:
            out_arguments.append(line)


struct Command(Copyable, Movable, Writable):
    """Defines a CLI command prototype with its arguments and handles parsing.

    Examples:

    ```mojo
    from argmojo import Command, Argument
    var command = Command("myapp", "A sample application")
    command.add_argument(Argument("verbose", help="Enable verbose output").long["verbose"]().short["v"]().flag())
    var result = command.parse()
    ```
    """

    # === Public fields ===
    var name: String
    """The command name (typically the program name)."""
    var description: String
    """A short description of the command, shown in help text."""
    var version: String
    """Version string for --version output."""
    var arguments: List[Argument]
    """Registered argument definitions."""
    var subcommands: List[Command]
    """Registered subcommand definitions. Each is a full Command instance."""

    # === Private fields — Group constraints ===
    var _exclusive_groups: List[List[String]]
    """Groups of mutually exclusive argument names."""
    var _required_groups: List[List[String]]
    """Groups of arguments that must be provided together."""
    var _one_required_groups: List[List[String]]
    """Groups where at least one argument must be provided."""
    var _conditional_reqs: List[List[String]]
    """Pairs [target, condition]: target is required when condition is present."""
    var _implications: List[List[String]]
    """Pairs [trigger, implied]: when trigger is set, implied is auto-set."""

    # === Private fields — Subcommand behavior ===
    var _is_help_subcommand: Bool
    """True for the auto-inserted 'help' pseudo-subcommand.
    Never set this manually; use `add_subcommand()` to register subcommands and
    `disable_help_subcommand()` to opt out.
    """
    var _help_subcommand_enabled: Bool
    """When True (default), auto-insert a 'help' subcommand on first 
    `add_subcommand()` call."""
    var _command_aliases: List[String]
    """Alternate names for this command when used as a subcommand.
    Add entries via `command_aliases()`.  Aliases are matched during
    subcommand dispatch and appear inline next to the primary name in
    help (e.g., "clone, cl"), but are not shown as separate entries."""
    var _is_hidden: Bool
    """When True, this command is excluded from help output, shell
    completions, and 'available commands' error lists, but remains
    dispatchable by exact name or alias.  Set via `hidden()`."""

    # === Private fields — Parser behavior ===
    var _help_on_no_arguments: Bool
    """When True, show help and exit if no arguments are provided."""
    var _allow_negative_numbers: Bool
    """When True, tokens matching negative-number format (-N, -N.N, -NeX)
    are always treated as positional arguments.
    When False (default), the same treatment applies automatically whenever
    no registered short option uses a digit character (auto-detect).
    Enable explicitly via `allow_negative_numbers()` when you have a digit
    short option and still need negative-number literals to pass through."""
    var _allow_negative_expressions: Bool
    """When True, single-hyphen tokens that are not known short options
    are treated as positional arguments.  This handles expressions like
    `-1/3*pi` or `-e` (when `-e` is not a registered short flag).
    For tokens with one or more characters after the hyphen, this applies
    only when the first character after `-` does not match a registered
    short option; otherwise the token continues to parse as a short option
    sequence or short option with attached value."""
    var _allow_positional_with_subcommands: Bool
    """When True, allows mixing positional arguments with subcommands.
    By default (False), registering a positional arg on a Command that already 
    has subcommands (or vice versa) raises an Error at registration time.
    Call `allow_positional_with_subcommands()` to opt in explicitly."""
    var _response_file_prefix: String
    """Character prefix that marks a response-file token (e.g. `@`).
    When a token starts with this prefix, the remainder is treated as a
    file path.  Each line of the file is inserted as a separate argument.
    Set via `response_file_prefix()`.  Empty string means disabled."""
    var _response_file_max_depth: Int
    """Maximum nesting depth for recursive response-file expansion.
    Prevents infinite loops when file A references file B and vice versa."""
    var _disable_fullwidth_correction: Bool
    """When True, disable automatic full-width → half-width character
    correction on option tokens.  By default (False), tokens starting
    with `-` that contain fullwidth ASCII characters (`U+FF01`–
    `U+FF5E`) or fullwidth spaces (`U+3000`) are auto-corrected
    with a warning.  Call `disable_fullwidth_correction()` to opt out."""
    var _disable_punctuation_correction: Bool
    """When True, disable CJK punctuation detection in error recovery.
    By default (False), when an unknown option is encountered, common
    CJK punctuation (e.g. em-dash `U+2014`) is substituted before
    running Levenshtein typo suggestion.  Call
    `disable_punctuation_correction()` to opt out."""

    # === Private fields — Interactive & confirmation ===
    var _confirmation_enabled: Bool
    """When True, the command prompts the user for confirmation before
    returning the parse result.  If `--yes` / `-y` is provided on
    the command line, the prompt is skipped.  Enable via
    `confirmation_option()`."""
    var _confirmation_prompt: String
    """The prompt text shown when asking for confirmation.
    Empty until `confirmation_option()` is called."""

    # === Private fields — Help & display ===
    var _header_color: String
    """ANSI code for section headers (Usage, Arguments, Options)."""
    var _argument_color: String
    """Last bulk colour set via `argument_color[]()`.

    Not used directly in rendering — the six granular fields
    (`_program_color`, `_short_option_color`, `_long_option_color`,
    `_value_color`, `_positional_color`, `_command_color`) are what the
    formatter reads.  Retained so callers can query the most-recent
    bulk colour if needed.
    """
    var _warn_color: String
    """ANSI code for deprecation warning messages (default: orange)."""
    var _error_color: String
    """ANSI code for parse error messages (default: red)."""
    var _program_color: String
    """ANSI code for the program name in the usage line."""
    var _short_option_color: String
    """ANSI code for short option names (-h, -p)."""
    var _long_option_color: String
    """ANSI code for long option names (--help, --port)."""
    var _value_color: String
    """ANSI code for value names / metavar (PORT, <HOST>)."""
    var _positional_color: String
    """ANSI code for positional argument names."""
    var _command_color: String
    """ANSI code for subcommand names in the Commands section."""
    var _custom_usage: String
    """When non-empty, replaces the auto-generated usage line.
    Set via `usage("...")`."""
    var _tips: List[String]
    """User-defined tips shown at the bottom of the help message.
    Add entries via `add_tip()`.  Each tip is printed on its own line
    prefixed with the same bold `tip:` label as the built-in hint."""

    # === Private fields — Shell completions ===
    var _completions_enabled: Bool
    """When True (default), a built-in completion trigger is active.
    Call `disable_default_completions()` to opt out entirely."""
    var _completions_name: String
    """The name used for the built-in completion trigger.
    Defaults to `"completions"` → `--completions <shell>`.
    Change via `completions_name()`."""
    var _completions_is_subcommand: Bool
    """When True, the completion trigger is a subcommand instead of an
    option.  Default False → `--completions`.  Call
    `completions_as_subcommand()` to switch to `myapp completions bash`."""

    # === Private fields — Auto-dispatch ===
    var _run_function: Optional[def(ParseResult) thin raises -> None]
    """Optional run function for auto-dispatch.  When set via
    `set_run_function()`, the `execute()` method will call this
    function with the parsed result.  For commands with subcommands,
    `execute()` walks the subcommand chain and invokes the matching
    handler."""

    # ===------------------------------------------------------------------=== #
    # Life cycle methods
    # ===------------------------------------------------------------------=== #

    def __init__(
        out self,
        name: String,
        description: String = "",
        version: String = "0.1.0",
    ):
        """Creates a new Command.

        Args:
            name: The command name.
            description: A short description for help text.
            version: Version string.
        """
        self.name = name
        self.description = description
        self.version = version
        self.arguments = List[Argument]()
        self.subcommands = List[Command]()
        # ── Group constraints ──
        self._exclusive_groups = List[List[String]]()
        self._required_groups = List[List[String]]()
        self._one_required_groups = List[List[String]]()
        self._conditional_reqs = List[List[String]]()
        self._implications = List[List[String]]()
        # ── Subcommand behavior ──
        self._is_help_subcommand = False
        self._help_subcommand_enabled = True
        self._command_aliases = List[String]()
        self._is_hidden = False
        # ── Parser behavior ──
        self._help_on_no_arguments = False
        self._allow_negative_numbers = False
        self._allow_negative_expressions = False
        self._allow_positional_with_subcommands = False
        self._response_file_prefix = String("")
        self._response_file_max_depth = 10
        self._disable_fullwidth_correction = False
        self._disable_punctuation_correction = False
        # ── Interactive & confirmation ──
        self._confirmation_enabled = False
        self._confirmation_prompt = String("")
        # ── Help & display ──
        self._header_color = _DEFAULT_HEADER_COLOR
        self._argument_color = _DEFAULT_ARGUMENT_COLOR
        self._warn_color = _DEFAULT_WARN_COLOR
        self._error_color = _DEFAULT_ERROR_COLOR
        self._program_color = _DEFAULT_PROGRAM_COLOR
        self._short_option_color = _DEFAULT_SHORT_OPTION_COLOR
        self._long_option_color = _DEFAULT_LONG_OPTION_COLOR
        self._value_color = _DEFAULT_VALUE_COLOR
        self._positional_color = _DEFAULT_POSITIONAL_COLOR
        self._command_color = _DEFAULT_COMMAND_COLOR
        self._custom_usage = String("")
        self._tips = List[String]()
        # ── Shell completions ──
        self._completions_enabled = True
        self._completions_name = String("completions")
        self._completions_is_subcommand = False
        # ── Auto-dispatch ──
        self._run_function = None

    def __deinit__(deinit self):
        """Destroys the Command, releasing all owned fields.

        The compiler cannot synthesise this destructor implicitly: the
        ``subcommands`` field makes Command recursive, and deducing
        ``List[Command]: Deinitable`` would require ``Command: Deinitable``,
        which is what is being deduced.  Declaring ``__deinit__`` explicitly
        breaks that cycle.  The body is empty because the fields are still
        destroyed automatically once it returns.
        """
        pass

    def __init__(out self, *, deinit move: Self):
        """Moves a Command, transferring ownership of all fields.

        Args:
            move: The Command to move from.
        """
        self.name = move.name^
        self.description = move.description^
        self.version = move.version^
        self.arguments = move.arguments^
        self.subcommands = move.subcommands^
        # ── Group constraints ──
        self._exclusive_groups = move._exclusive_groups^
        self._required_groups = move._required_groups^
        self._one_required_groups = move._one_required_groups^
        self._conditional_reqs = move._conditional_reqs^
        self._implications = move._implications^
        # ── Subcommand behavior ──
        self._is_help_subcommand = move._is_help_subcommand
        self._help_subcommand_enabled = move._help_subcommand_enabled
        self._command_aliases = move._command_aliases^
        self._is_hidden = move._is_hidden
        # ── Parser behavior ──
        self._help_on_no_arguments = move._help_on_no_arguments
        self._allow_negative_numbers = move._allow_negative_numbers
        self._allow_negative_expressions = move._allow_negative_expressions
        self._allow_positional_with_subcommands = (
            move._allow_positional_with_subcommands
        )
        self._response_file_prefix = move._response_file_prefix^
        self._response_file_max_depth = move._response_file_max_depth
        self._disable_fullwidth_correction = move._disable_fullwidth_correction
        self._disable_punctuation_correction = (
            move._disable_punctuation_correction
        )
        # ── Interactive & confirmation ──
        self._confirmation_enabled = move._confirmation_enabled
        self._confirmation_prompt = move._confirmation_prompt^
        # ── Help & display ──
        self._header_color = move._header_color^
        self._argument_color = move._argument_color^
        self._warn_color = move._warn_color^
        self._error_color = move._error_color^
        self._program_color = move._program_color^
        self._short_option_color = move._short_option_color^
        self._long_option_color = move._long_option_color^
        self._value_color = move._value_color^
        self._positional_color = move._positional_color^
        self._command_color = move._command_color^
        self._custom_usage = move._custom_usage^
        self._tips = move._tips^
        # ── Shell completions ──
        self._completions_enabled = move._completions_enabled
        self._completions_name = move._completions_name^
        self._completions_is_subcommand = move._completions_is_subcommand
        # ── Auto-dispatch ──
        self._run_function = move._run_function^

    def __init__(out self, *, copy: Self):
        """Creates a deep copy of a Command.

        All field data — including registered arguments and subcommands — is
        duplicated.  Builder-pattern usage with `add_subcommand(sub^)`
        moves rather than copies, so this is only triggered when a
        `Command` value is assigned via `=`.

        Args:
            copy: The Command to copy from.
        """
        self.name = copy.name
        self.description = copy.description
        self.version = copy.version
        self.arguments = copy.arguments.copy()
        self.subcommands = copy.subcommands.copy()
        # ── Group constraints ──
        self._exclusive_groups = List[List[String]]()
        for i in range(len(copy._exclusive_groups)):
            self._exclusive_groups.append(copy._exclusive_groups[i].copy())
        self._required_groups = List[List[String]]()
        for i in range(len(copy._required_groups)):
            self._required_groups.append(copy._required_groups[i].copy())
        self._one_required_groups = List[List[String]]()
        for i in range(len(copy._one_required_groups)):
            self._one_required_groups.append(
                copy._one_required_groups[i].copy()
            )
        self._conditional_reqs = List[List[String]]()
        for i in range(len(copy._conditional_reqs)):
            self._conditional_reqs.append(copy._conditional_reqs[i].copy())
        self._implications = List[List[String]]()
        for i in range(len(copy._implications)):
            self._implications.append(copy._implications[i].copy())
        # ── Subcommand behavior ──
        self._is_help_subcommand = copy._is_help_subcommand
        self._help_subcommand_enabled = copy._help_subcommand_enabled
        self._command_aliases = copy._command_aliases.copy()
        self._is_hidden = copy._is_hidden
        # ── Parser behavior ──
        self._help_on_no_arguments = copy._help_on_no_arguments
        self._allow_negative_numbers = copy._allow_negative_numbers
        self._allow_negative_expressions = copy._allow_negative_expressions
        self._allow_positional_with_subcommands = (
            copy._allow_positional_with_subcommands
        )
        self._response_file_prefix = copy._response_file_prefix
        self._response_file_max_depth = copy._response_file_max_depth
        self._disable_fullwidth_correction = copy._disable_fullwidth_correction
        self._disable_punctuation_correction = (
            copy._disable_punctuation_correction
        )
        # ── Interactive & confirmation ──
        self._confirmation_enabled = copy._confirmation_enabled
        self._confirmation_prompt = copy._confirmation_prompt
        # ── Help & display ──
        self._header_color = copy._header_color
        self._argument_color = copy._argument_color
        self._warn_color = copy._warn_color
        self._error_color = copy._error_color
        self._program_color = copy._program_color
        self._short_option_color = copy._short_option_color
        self._long_option_color = copy._long_option_color
        self._value_color = copy._value_color
        self._positional_color = copy._positional_color
        self._command_color = copy._command_color
        self._custom_usage = copy._custom_usage
        self._tips = copy._tips.copy()
        # ── Shell completions ──
        self._completions_enabled = copy._completions_enabled
        self._completions_name = copy._completions_name
        self._completions_is_subcommand = copy._completions_is_subcommand
        # ── Auto-dispatch ──
        self._run_function = copy._run_function

    # ===------------------------------------------------------------------=== #
    # Builder methods for configuring the command
    # ===------------------------------------------------------------------=== #

    # ── Registration ──

    def add_argument(mut self, var argument: Argument) raises:
        """Registers an argument definition.

        Raises:
            Error if adding a positional argument to a Command that already
            has subcommands registered (unless
            `allow_positional_with_subcommands()` has been called), or if
            the argument's name, long flag, short flag, or any alias
            collides with an already-registered argument.

        Args:
            argument: The Argument to register.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("verbose", help="Enable verbose output"))
        var result = command.parse()
        ```
        """
        # Guard: positional arguments + subcommands require explicit opt-in.
        if (
            argument._is_positional
            and len(self.subcommands) > 0
            and not self._allow_positional_with_subcommands
        ):
            raise Error(
                String(
                    "Cannot add positional argument '",
                    argument.name,
                    "' to '",
                    self.name,
                    (
                        "' which already has subcommands. Call"
                        " allow_positional_with_subcommands() to opt in"
                    ),
                )
            )
        # Guard: require_equals / default_if_no_value + multi-value is unsupported.
        if (
            argument._require_equals or argument._has_default_if_no_value
        ) and argument._number_of_values > 0:
            raise Error(
                String(
                    "Argument '",
                    argument.name,
                    (
                        "': .require_equals() / .default_if_no_value() cannot"
                        " be combined with .number_of_values[N]() (multi-value"
                        " options)"
                    ),
                )
            )
        # Guard: remainder must not be combined with long/short (it is positional-only).
        if argument._is_remainder and (
            argument._long_name or argument._short_name
        ):
            raise Error(
                String(
                    "Argument '",
                    argument.name,
                    (
                        "': .remainder() is for positional arguments only;"
                        " remove .long() / .short()"
                    ),
                )
            )
        # Guard: at most one remainder positional is allowed.
        if argument._is_remainder:
            for _ri in range(len(self.arguments)):
                if self.arguments[_ri]._is_remainder:
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            (
                                "': only one .remainder() positional is allowed"
                                " (already set on '"
                            ),
                            self.arguments[_ri].name,
                            "')",
                        )
                    )
        # Guard: no positional may be added after a remainder.
        if argument._is_positional and not argument._is_remainder:
            for _ri in range(len(self.arguments)):
                if self.arguments[_ri]._is_remainder:
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            (
                                "': cannot add a positional argument after"
                                " a .remainder() positional ('"
                            ),
                            self.arguments[_ri].name,
                            "')",
                        )
                    )
        # Guard: .prompt() conflicts with help_on_no_arguments().
        if argument._prompt and self._help_on_no_arguments:
            raise Error(
                String(
                    "Argument '",
                    argument.name,
                    (
                        "': .prompt() cannot be used on a command with"
                        " help_on_no_arguments() — when no arguments are"
                        " provided, help is shown and prompting never runs."
                        " Remove help_on_no_arguments() or .prompt()"
                    ),
                )
            )
        # Guard: .password() only makes sense on value-taking arguments.
        if argument._hide_input and (argument._is_flag or argument._is_count):
            raise Error(
                String(
                    "Argument '",
                    argument.name,
                    (
                        "': .password() cannot be used on a flag or count"
                        " argument — it only applies to value-taking arguments"
                    ),
                )
            )
        # Guard: a count ceiling only makes sense on a count argument.
        if argument._has_count_max and not argument._is_count:
            raise Error(
                String(
                    "Argument '",
                    argument.name,
                    "': .max[]() can only be used together with .count()",
                )
            )
        # Guard: the default value has to make sense for the argument kind.
        # Checking here means a bad default is reported when the developer
        # registers the argument, not when an end user runs the program.
        if argument._has_default:
            if len(argument._choice_values) > 0:
                var default_allowed = False
                for _ci in range(len(argument._choice_values)):
                    if argument._choice_values[_ci] == argument._default_value:
                        default_allowed = True
                        break
                if not default_allowed:
                    var allowed = String("")
                    for _ci in range(len(argument._choice_values)):
                        if _ci > 0:
                            allowed += ", "
                        allowed += String(
                            "'", argument._choice_values[_ci], "'"
                        )
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            "': default value '",
                            argument._default_value,
                            "' is not one of the choices (",
                            allowed,
                            ")",
                        )
                    )
            if argument._is_count:
                try:
                    _ = atol(argument._default_value)
                except:
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            "': .count() default must be an integer, got '",
                            argument._default_value,
                            "'",
                        )
                    )
            elif argument._is_flag and not _is_bool_literal(
                argument._default_value
            ):
                raise Error(
                    String(
                        "Argument '",
                        argument.name,
                        (
                            "': .flag() default must be a boolean literal"
                            " (true/false, 1/0, yes/no, on/off), got '"
                        ),
                        argument._default_value,
                        "'",
                    )
                )
            elif argument._is_map and "=" not in argument._default_value:
                raise Error(
                    String(
                        "Argument '",
                        argument.name,
                        (
                            "': .map_option() default must be in key=value"
                            " form, got '"
                        ),
                        argument._default_value,
                        "'",
                    )
                )
        # Guard: default_if_no_value must also honour the declared choices.
        if (
            argument._has_default_if_no_value
            and len(argument._choice_values) > 0
        ):
            var dnv_allowed = False
            for _ci in range(len(argument._choice_values)):
                if (
                    argument._choice_values[_ci]
                    == argument._default_if_no_value
                ):
                    dnv_allowed = True
                    break
            if not dnv_allowed:
                var allowed2 = String("")
                for _ci in range(len(argument._choice_values)):
                    if _ci > 0:
                        allowed2 += ", "
                    allowed2 += String("'", argument._choice_values[_ci], "'")
                raise Error(
                    String(
                        "Argument '",
                        argument.name,
                        "': default_if_no_value '",
                        argument._default_if_no_value,
                        "' is not one of the choices (",
                        allowed2,
                        ")",
                    )
                )
        # Guard: a persistent argument must not collide with a local argument
        # of a subcommand that is already registered.  `add_subcommand()` runs
        # the same check the other way round; without this one the outcome
        # would depend on the order the two calls happen to be made in, and a
        # late `.persistent()` argument would be injected on top of the
        # child's own, showing up twice in its help.
        if argument._is_persistent:
            for _si in range(len(self.subcommands)):
                for _ci in range(len(self.subcommands[_si].arguments)):
                    ref ca = self.subcommands[_si].arguments[_ci]
                    if (
                        argument._long_name
                        and ca._long_name
                        and argument._long_name == ca._long_name
                    ):
                        raise Error(
                            String(
                                "Persistent flag '--",
                                argument._long_name,
                                "' on '",
                                self.name,
                                "' conflicts with '--",
                                ca._long_name,
                                "' on subcommand '",
                                self.subcommands[_si].name,
                                "'",
                            )
                        )
                    if (
                        argument._short_name
                        and ca._short_name
                        and argument._short_name == ca._short_name
                    ):
                        raise Error(
                            String(
                                "Persistent flag '-",
                                argument._short_name,
                                "' on '",
                                self.name,
                                "' conflicts with '-",
                                ca._short_name,
                                "' on subcommand '",
                                self.subcommands[_si].name,
                                "'",
                            )
                        )
        # Guard: duplicate internal name.
        for _di in range(len(self.arguments)):
            if self.arguments[_di].name == argument.name:
                raise Error(
                    String(
                        "Argument '",
                        argument.name,
                        (
                            "': duplicate name — an argument with the same"
                            " name is already registered on '"
                        ),
                        self.name,
                        "'",
                    )
                )
        # Guard: duplicate long name (including alias collisions).
        if argument._long_name:
            for _di in range(len(self.arguments)):
                if (
                    self.arguments[_di]._long_name
                    and self.arguments[_di]._long_name == argument._long_name
                ):
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            "': duplicate long flag '--",
                            argument._long_name,
                            "' — already used by argument '",
                            self.arguments[_di].name,
                            "' on '",
                            self.name,
                            "'",
                        )
                    )
                # Check new argument's long name against existing aliases.
                for _ai in range(len(self.arguments[_di]._alias_names)):
                    if (
                        self.arguments[_di]._alias_names[_ai]
                        == argument._long_name
                    ):
                        raise Error(
                            String(
                                "Argument '",
                                argument.name,
                                "': long flag '--",
                                argument._long_name,
                                "' collides with alias of argument '",
                                self.arguments[_di].name,
                                "' on '",
                                self.name,
                                "'",
                            )
                        )
        # Guard: new argument's aliases against existing long names and aliases.
        for _ni in range(len(argument._alias_names)):
            for _di in range(len(self.arguments)):
                if (
                    self.arguments[_di]._long_name
                    and self.arguments[_di]._long_name
                    == argument._alias_names[_ni]
                ):
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            "': alias '--",
                            argument._alias_names[_ni],
                            "' collides with long flag of argument '",
                            self.arguments[_di].name,
                            "' on '",
                            self.name,
                            "'",
                        )
                    )
                for _ai in range(len(self.arguments[_di]._alias_names)):
                    if (
                        self.arguments[_di]._alias_names[_ai]
                        == argument._alias_names[_ni]
                    ):
                        raise Error(
                            String(
                                "Argument '",
                                argument.name,
                                "': alias '--",
                                argument._alias_names[_ni],
                                "' collides with alias of argument '",
                                self.arguments[_di].name,
                                "' on '",
                                self.name,
                                "'",
                            )
                        )
        # Guard: duplicate short name.
        if argument._short_name:
            for _di in range(len(self.arguments)):
                if (
                    self.arguments[_di]._short_name
                    and self.arguments[_di]._short_name == argument._short_name
                ):
                    raise Error(
                        String(
                            "Argument '",
                            argument.name,
                            "': duplicate short flag '-",
                            argument._short_name,
                            "' — already used by argument '",
                            self.arguments[_di].name,
                            "' on '",
                            self.name,
                            "'",
                        )
                    )
        self.arguments.append(argument^)

    def add_subcommand(mut self, var sub: Command) raises:
        """Registers a subcommand.

        A subcommand is a full `Command` instance that handles a specific verb
        (e.g. `app search …`, `app init …`).  After parsing, the selected
        subcommand name is stored in `result.subcommand` and its own parsed
        values are available via `result.get_subcommand_result()`.

        Args:
            sub: The subcommand `Command` to register.

        Raises:
            Error if a persistent argument on this command shares a `long_name`
            or `short_name` with any local argument on `sub`.

        Examples:

        ```mojo
        from argmojo import Command, Argument

        var app = Command("app", "My CLI tool", version="0.3.0")

        var search = Command("search", "Search for patterns")
        search.add_argument(Argument("pattern", help="Search pattern").required().positional())

        var init = Command("init", "Initialize a new project")
        init.add_argument(Argument("name", help="Project name").required().positional())

        app.add_subcommand(search^)
        app.add_subcommand(init^)
        ```
        """
        # Guard: subcommands + positional arguments require explicit opt-in.
        if not self._allow_positional_with_subcommands:
            for _pi in range(len(self.arguments)):
                if self.arguments[_pi]._is_positional:
                    raise Error(
                        String(
                            "Cannot add subcommand '",
                            sub.name,
                            "' to '",
                            self.name,
                            "' which already has positional argument '",
                            self.arguments[_pi].name,
                            (
                                "'. Call"
                                " allow_positional_with_subcommands() to opt in"
                            ),
                        )
                    )
        # Conflict check: persistent parent arguments must not share names with
        # any local arg in the child — that would make the option ambiguous
        # after injection.
        for pi in range(len(self.arguments)):
            if not self.arguments[pi]._is_persistent:
                continue
            var pa = self.arguments[pi].copy()
            for ci in range(len(sub.arguments)):
                var ca = sub.arguments[ci].copy()
                if (
                    pa._long_name
                    and ca._long_name
                    and pa._long_name == ca._long_name
                ):
                    raise Error(
                        String(
                            "Persistent flag '--",
                            pa._long_name,
                            "' on '",
                            self.name,
                            "' conflicts with '--",
                            ca._long_name,
                            "' on subcommand '",
                            sub.name,
                            "'",
                        )
                    )
                if (
                    pa._short_name
                    and ca._short_name
                    and pa._short_name == ca._short_name
                ):
                    raise Error(
                        String(
                            "Persistent flag '-",
                            pa._short_name,
                            "' on '",
                            self.name,
                            "' conflicts with '-",
                            ca._short_name,
                            "' on subcommand '",
                            sub.name,
                            "'",
                        )
                    )
        # Auto-register the 'help' subcommand as the first entry once.
        # This keeps help discoverable at a fixed position (index 0) while
        # user-defined subcommands remain in registration order after it.
        # Disabled via disable_help_subcommand(); guard prevents duplicates.
        if self._help_subcommand_enabled and self._find_subcommand("help") < 0:
            var h = Command("help", "Show help for a subcommand")
            h._is_help_subcommand = True
            self.subcommands.append(h^)
        self.subcommands.append(sub^)

    def add_parent(mut self, parent: Command) raises:
        """Inherits argument definitions and group constraints from a parent.

        All arguments registered on `parent` are copied into this command,
        and all group constraints (mutually exclusive, required together,
        one-required, conditional requirements, implications) are inherited.

        This is equivalent to Python argparse's `parents` parameter — it
        lets you share a common set of `Argument` definitions across
        multiple `Command` instances without repeating them.

        The parent should **not** have `--help` / `-h` registered as a
        user argument (the built-in help is always present), but any other
        argument is fine.  All validation guards in `add_argument()` run
        on each inherited argument as usual.

        Args:
            parent: The Command whose arguments and constraints to inherit.

        Raises:
            Error if any inherited argument violates registration guards.

        Examples:

        ```mojo
        from argmojo import Command, Argument

        var shared = Command("_shared")
        shared.add_argument(
            Argument("verbose", help="Enable verbose output")
            .long["verbose"]()
            .short["v"]()
            .flag()
        )
        shared.add_argument(
            Argument("format", help="Output format")
            .long["format"]()
            .short["f"]()
            .choice["json"]()
            .choice["yaml"]()
        )

        var cmd_a = Command("cmd_a", "First command")
        cmd_a.add_parent(shared)

        var cmd_b = Command("cmd_b", "Second command")
        cmd_b.add_parent(shared)
        ```
        """
        # Stage arguments with rollback: if any add_argument() raises (e.g.
        # name/short/long conflict), undo partially-added arguments so that
        # self is not left in a half-inherited state.
        var orig_len = len(self.arguments)
        try:
            for i in range(len(parent.arguments)):
                self.add_argument(parent.arguments[i].copy())
        except e:
            while len(self.arguments) > orig_len:
                _ = self.arguments.pop()
            raise e^
        # All arguments inherited successfully; copy constraint groups.
        for i in range(len(parent._exclusive_groups)):
            self._exclusive_groups.append(parent._exclusive_groups[i].copy())
        for i in range(len(parent._required_groups)):
            self._required_groups.append(parent._required_groups[i].copy())
        for i in range(len(parent._one_required_groups)):
            self._one_required_groups.append(
                parent._one_required_groups[i].copy()
            )
        for i in range(len(parent._conditional_reqs)):
            self._conditional_reqs.append(parent._conditional_reqs[i].copy())
        for i in range(len(parent._implications)):
            self._implications.append(parent._implications[i].copy())

    # ── Group constraints ──

    def mutually_exclusive(mut self, var names: List[String]) raises:
        """Declares a group of mutually exclusive arguments.

        At most one argument from each group may be provided. Parsing
        will fail if more than one is present.

        All names must refer to arguments already registered via
        `add_argument()`.  An `Error` is raised immediately if any
        name is unknown, so that typos are caught during command
        construction rather than at end-user runtime.

        Args:
            names: The internal names of the arguments in the group.

        Raises:
            Error: If any name in the group is not a registered argument.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("json", help="Output as JSON").long["json"]().flag())
        command.add_argument(Argument("yaml", help="Output as YAML").long["yaml"]().flag())
        command.mutually_exclusive(["json", "yaml"])
        ```
        """
        if len(names) == 0:
            raise Error("mutually_exclusive(): 'names' list must not be empty")
        var unique = List[String]()
        for ni in range(len(names)):
            var dup = False
            for ui in range(len(unique)):
                if unique[ui] == names[ni]:
                    dup = True
                    break
            if dup:
                continue  # Proceed to the next name; duplicates are ignored.
            var found = False
            for ai in range(len(self.arguments)):
                if self.arguments[ai].name == names[ni]:
                    found = True
                    break
            if not found:
                raise Error(
                    String(
                        "mutually_exclusive(): unknown argument '",
                        names[ni],
                        "'",
                    )
                )
            unique.append(names[ni])
        self._exclusive_groups.append(unique^)

    def required_together(mut self, var names: List[String]) raises:
        """Declares a group of arguments that must be provided together.

        If any argument from the group is provided, all others in the
        group must also be provided. Parsing will fail otherwise.

        All names must refer to arguments already registered via
        `add_argument()`.  An `Error` is raised immediately if any
        name is unknown, so that typos are caught during command
        construction rather than at end-user runtime.

        Args:
            names: The internal names of the arguments in the group.

        Raises:
            Error: If any name in the group is not a registered argument.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("username", help="Auth username").long["username"]().short["u"]())
        command.add_argument(Argument("password", help="Auth password").long["password"]().short["p"]())
        command.required_together(["username", "password"])
        ```
        """
        if len(names) == 0:
            raise Error("required_together(): 'names' list must not be empty")
        var unique = List[String]()
        for ni in range(len(names)):
            var dup = False
            for ui in range(len(unique)):
                if unique[ui] == names[ni]:
                    dup = True
                    break
            if dup:
                continue
            var found = False
            for ai in range(len(self.arguments)):
                if self.arguments[ai].name == names[ni]:
                    found = True
                    break
            if not found:
                raise Error(
                    String(
                        "required_together(): unknown argument '",
                        names[ni],
                        "'",
                    )
                )
            unique.append(names[ni])
        self._required_groups.append(unique^)

    def one_required(mut self, var names: List[String]) raises:
        """Declares a group where at least one argument must be provided.

        Parsing will fail if none of the arguments in the group are
        present on the command line.

        All names must refer to arguments already registered via
        `add_argument()`.  An `Error` is raised immediately if any
        name is unknown, so that typos are caught during command
        construction rather than at end-user runtime.

        Args:
            names: The internal names of the arguments in the group.

        Raises:
            Error: If any name in the group is not a registered argument.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("json", help="Output as JSON").long["json"]().flag())
        command.add_argument(Argument("yaml", help="Output as YAML").long["yaml"]().flag())
        command.one_required(["json", "yaml"])
        ```
        """
        if len(names) == 0:
            raise Error("one_required(): 'names' list must not be empty")
        var unique = List[String]()
        for ni in range(len(names)):
            var dup = False
            for ui in range(len(unique)):
                if unique[ui] == names[ni]:
                    dup = True
                    break
            if dup:
                continue
            var found = False
            for ai in range(len(self.arguments)):
                if self.arguments[ai].name == names[ni]:
                    found = True
                    break
            if not found:
                raise Error(
                    String("one_required(): unknown argument '", names[ni], "'")
                )
            unique.append(names[ni])
        self._one_required_groups.append(unique^)

    def required_if(mut self, target: String, condition: String) raises:
        """Declares that an argument is required when another is present.

        When `condition` is provided on the command line, `target`
        must also be provided.  Parsing will fail otherwise.

        Both `target` and `condition` must refer to arguments already
        registered via `add_argument()`.  An `Error` is raised
        immediately if either name is unknown, so that typos are caught
        during command construction rather than at end-user runtime.

        Args:
            target: The name of the argument that becomes required.
            condition: The name of the argument that triggers the requirement.

        Raises:
            Error: If either name is not a registered argument.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("save", help="Save results").long["save"]().flag())
        command.add_argument(Argument("output", help="Output path").long["output"]().short["o"]())
        command.required_if("output", "save")
        ```
        """
        if target == condition:
            raise Error(
                String(
                    "required_if(): target and condition must differ, got '",
                    target,
                    "'",
                )
            )
        # Fixed-size, never grown and never escapes: an `Array` keeps this
        # validation scratch buffer inline on the stack (no heap allocation).
        var checks: Array[String, 2] = [target.copy(), condition.copy()]
        for ci in range(checks.length):
            var found = False
            for ai in range(len(self.arguments)):
                if self.arguments[ai].name == checks[ci]:
                    found = True
                    break
            if not found:
                raise Error(
                    String("required_if(): unknown argument '", checks[ci], "'")
                )
        var pair: List[String] = [target, condition]
        self._conditional_reqs.append(pair^)

    def implies(mut self, trigger: String, implied: String) raises:
        """Declares that setting one argument automatically sets another.

        When `trigger` is present in the parse result, `implied` is
        automatically set (as a flag set to `True`, or a count
        incremented by 1).  Chains are supported: if A implies B and B
        implies C, setting A will also set C.  Circular implications are
        detected at registration time and raise an error.

        Both `trigger` and `implied` must be registered arguments.
        The `implied` argument must be a `.flag()` or `.count()`
        argument — value-taking, positional, append, and map arguments
        are not supported as implication targets.

        Args:
            trigger: The argument whose presence triggers the implication.
            implied: The argument that is automatically set.

        Raises:
            Error if adding this implication would create a cycle, if
            either argument is unknown, or if the implied argument is
            not a flag or count.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("debug", help="Debug mode").long["debug"]().flag())
        command.add_argument(Argument("verbose", help="Verbose output").long["verbose"]().flag())
        command.implies("debug", "verbose")
        # --debug now automatically sets --verbose as well
        ```
        """
        # Validate that both trigger and implied are registered arguments.
        var trigger_found = False
        for i in range(len(self.arguments)):
            if self.arguments[i].name == trigger:
                trigger_found = True
                break
        if not trigger_found:
            raise Error(
                String("implies(): unknown trigger argument '", trigger, "'")
            )

        var implied_found = False
        var implied_kind = String("flag")  # "flag" or "count"
        for i in range(len(self.arguments)):
            if self.arguments[i].name == implied:
                implied_found = True
                if self.arguments[i]._is_count:
                    implied_kind = "count"
                elif not self.arguments[i]._is_flag:
                    raise Error(
                        String(
                            "implies(): implied argument '",
                            implied,
                            "' must be a flag() or count()",
                        )
                    )
                break
        if not implied_found:
            raise Error(
                String("implies(): unknown implied argument '", implied, "'")
            )

        # Cycle detection: check if `trigger` is reachable from `implied`.
        # If so, adding implied→...→trigger would form a cycle.
        if trigger == implied:
            raise Error(
                String(
                    "Implication cycle detected: '", trigger, "' implies itself"
                )
            )
        # DFS from `implied` following existing edges.
        var visited = List[String]()
        var stack = List[String]()
        stack.append(implied)
        while len(stack) > 0:
            var current = stack.pop()
            # Check existing implications where `current` is the trigger.
            for i in range(len(self._implications)):
                if self._implications[i][0] == current:
                    var target = self._implications[i][1]
                    if target == trigger:
                        raise Error(
                            String(
                                "Implication cycle detected: adding '",
                                trigger,
                                "' implies '",
                                implied,
                                "' would create a cycle",
                            )
                        )
                    # Only visit each node once.
                    var already = False
                    for v in range(len(visited)):
                        if visited[v] == target:
                            already = True
                            break
                    if not already:
                        visited.append(target)
                        stack.append(target)
        # Store [trigger, implied, kind] triple.  The kind is used by
        # _apply_implications() to set the correct result field without
        # re-scanning self.arguments at parse time.
        var imp_triple: List[String] = [trigger, implied, implied_kind]
        self._implications.append(imp_triple^)

    # ── Subcommand behavior ──

    def command_aliases(mut self, var names: List[String]):
        """Registers alternate names for this command when used as a subcommand.

        Aliases are matched during subcommand dispatch and included in
        shell completion scripts, but they do **not** appear as separate
        entries in the `Commands:` help section.  Instead, aliases are
        shown inline next to the primary name.

        Args:
            names: The list of alias strings.

        Examples:

        ```mojo
        from argmojo import Command
        var clone = Command("clone", "Clone a repository")
        var aliases: List[String] = ["cl"]
        clone.command_aliases(aliases^)
        # Now: mgit cl ... is equivalent to mgit clone ...
        ```
        """
        for i in range(len(names)):
            self._command_aliases.append(names[i])

    def hidden(mut self):
        """Marks this subcommand as hidden.

        A hidden subcommand is excluded from help output, shell completion
        scripts, and the "Available commands" error message, but remains
        dispatchable by exact name or alias.  Useful for internal,
        experimental, or deprecated subcommands.

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("myapp", "A sample application")
        var debug = Command("debug", "Internal debug command")
        debug.hidden()
        app.add_subcommand(debug^)
        # 'debug' won't appear in --help or completions, but:
        #   app debug ...   still works
        ```
        """
        self._is_hidden = True

    def disable_help_subcommand(mut self):
        """Opts out of the auto-added `help` subcommand.

        By default, the first call to `add_subcommand()` automatically
        registers a `help` subcommand so that `app help <sub>` works as
        an alias for `app <sub> --help`.

        Call this before or after `add_subcommand()` to suppress the
        feature — useful when `"help"` is a legitimate first positional
        value (e.g. a search pattern or entity name).  After disabling, use
        `app <sub> --help` directly.

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("search", "Search engine")
        app.disable_help_subcommand()   # "help" is a valid search query
        # Now: `search help init`  →  positionals ["help", "init"] on root,
        #    so that you can do something like: search "help" in path "init".
        #    `search init --help`  →  shows init's help page
        ```
        """
        self._help_subcommand_enabled = False
        # Remove any already-inserted help subcommand.
        var new_subs = List[Command]()
        for i in range(len(self.subcommands)):
            if not self.subcommands[i]._is_help_subcommand:
                new_subs.append(self.subcommands[i].copy())
        self.subcommands = new_subs^

    def allow_positional_with_subcommands(mut self):
        """Allows a Command to have both positional arguments and subcommands.

        By default, ArgMojo follows the convention of cobra (Go) and clap
        (Rust): a Command with subcommands cannot also have positional
        arguments, because the parser cannot unambiguously distinguish a
        subcommand name from a positional value.

        Call this method **before** registering positional arguments and
        subcommands to opt in to the mixed mode.  In mixed mode, a token
        that exactly matches a registered subcommand name is dispatched;
        any other token falls through to the positional list.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var app = Command("tool", "Flexible tool")
        app.allow_positional_with_subcommands()
        app.add_argument(Argument("target", help="Default target").positional())
        var sub = Command("build", "Build the project")
        app.add_subcommand(sub^)
        # Now: tool build    → dispatch to 'build' subcommand
        #      tool foo.txt  → positional "foo.txt"
        ```
        """
        self._allow_positional_with_subcommands = True

    # ── Parser behavior ──

    def help_on_no_arguments(mut self) raises:
        """Enables showing help when invoked with no arguments.

        When enabled, calling the command with no arguments (only the
        program name) will print the help message and exit.

        Raises:
            Error if any registered argument has `.prompt()` enabled,
            since prompting is unreachable when help is shown on no arguments.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_argument(Argument("file", help="Input file").long["file"]().required())
        command.help_on_no_arguments()
        ```
        """
        # Guard: conflict with .prompt() arguments.
        for _pi in range(len(self.arguments)):
            if self.arguments[_pi]._prompt:
                raise Error(
                    String(
                        (
                            "help_on_no_arguments() cannot be used on a command"
                            " that has .prompt() arguments (argument '"
                        ),
                        self.arguments[_pi].name,
                        (
                            "'). When no arguments are provided, help is"
                            " shown and prompting never runs. Remove"
                            " help_on_no_arguments() or .prompt()"
                        ),
                    )
                )
        self._help_on_no_arguments = True

    def allow_negative_numbers(mut self):
        """Treats tokens that look like negative numbers as positional arguments.

        By default ArgMojo already auto-detects negative-number tokens
        (`-9`, `-3.14`, `-1.5e10`) and passes them through as
        positionals **when no registered short option starts with a digit**.
        Call this method explicitly when you have registered a digit short
        option (e.g., `-3` for `--triple`) and still need negative-number
        literals to be treated as positionals.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("calc", "Calculator")
        command.allow_negative_numbers()
        command.add_argument(Argument("expr", help="Expression").positional().required())
        # Now: calc -10.18  →  positionals = ["-10.18"]
        ```
        """
        self._allow_negative_numbers = True

    def allow_negative_expressions(mut self):
        """Treats single-hyphen tokens as positional arguments when they
        don't conflict with a known short option.

        This is a superset of `allow_negative_numbers()` — it also
        handles mathematical expressions like `-1/3*pi`, `-sin(2)`,
        or even arbitrary dash-prefixed strings like `-e` (when `-e`
        is not a registered short option).

        Rules:

        - If the first character after the hyphen does **not** match a
          registered short option, the token is consumed as a positional
          (e.g. `-1/3*pi` when `-1` is not registered).
        - If the first character **does** match a registered short option,
          the token is parsed normally (merged shorts like `-vp` or
          attached values like `-p10` continue to work).

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("calc", "Expression calculator")
        command.allow_negative_expressions()
        command.add_argument(Argument("expr", help="Expression").positional().required())
        command.add_argument(Argument("precision", help="Decimal places").long["precision"]().short["p"]())
        # Now: calc "-1/3*pi" -p 10  →  expr = "-1/3*pi", precision = "10"
        ```
        """
        self._allow_negative_expressions = True
        self._allow_negative_numbers = True

    # TODO: response_file_prefix[prefix: StringLiteral](mut self) for compile-time checks
    def response_file_prefix(mut self, prefix: String = "@"):
        """Enables response-file expansion for this command.

        When enabled, any token that starts with the given `prefix`
        is treated as a response-file reference.  The remainder of
        the token is the file path; each non-empty, non-comment line
        of that file is inserted as a separate argument in place of
        the original token.

        - Blank lines and lines starting with `#` are ignored.
        - Leading / trailing whitespace on each line is stripped.
        - Response files may reference other response files (recursive),
          up to the configured nesting depth (set via
          `response_file_max_depth[depth]()`; default 10).
        - To pass a literal token that starts with the prefix (e.g. an
          email `@user`), escape it by doubling the prefix: `@@user`
          is inserted as `@user`.

        Args:
            prefix: The prefix character(s) that introduce a response
                file (default `"@"`).

        Examples:

        ```mojo
        from argmojo import Command
        var command = Command("myapp", "A sample application")
        command.response_file_prefix()  # uses default '@'
        # Now: myapp @args.txt  reads arguments from args.txt
        ```
        """
        self._response_file_prefix = prefix

    def response_file_max_depth[depth: Int](mut self) where depth > 0:
        """Sets the maximum nesting depth for response-file expansion.

        Parameters:
            depth: Maximum recursion depth (default 10).
                Constraints: must be positive.
        """
        self._response_file_max_depth = depth

    def disable_fullwidth_correction(mut self):
        """Disables automatic full-width → half-width character correction.

        By default, ArgMojo detects fullwidth ASCII characters
        (`U+FF01`–`U+FF5E`) and fullwidth spaces (`U+3000`) in
        option tokens (those starting with `-`) and auto-corrects them
        to their halfwidth equivalents with a warning.  This helps CJK
        users who forget to switch input methods.

        Call this method to disable that correction entirely — useful
        when strict parsing is preferred.

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("myapp", "My CLI")
        app.disable_fullwidth_correction()
        # Now: －－ｖｅｒｂｏｓｅ is NOT corrected → unknown option error
        ```
        """
        self._disable_fullwidth_correction = True

    def disable_punctuation_correction(mut self):
        """Disables CJK punctuation detection in error recovery.

        By default, when an unknown option is encountered, ArgMojo tries
        substituting common CJK punctuation (e.g. em-dash `——` →
        `--`) before running Levenshtein typo suggestion.  This helps
        CJK users who accidentally type Chinese punctuation.

        Call this method to disable that behaviour — useful when strict
        error messages are preferred.

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("myapp", "My CLI")
        app.disable_punctuation_correction()
        # Now: ——verbose will NOT attempt em-dash → hyphen correction
        ```
        """
        self._disable_punctuation_correction = True

    # ── Interactive & confirmation ──

    def confirmation_option(mut self) raises:
        """Adds a `--yes` / `-y` flag to skip a confirmation prompt.

        When enabled, the command will prompt the user with
        `"Are you sure? [y/N]: "` after parsing (and after interactive
        prompting, if any) but before validation.  If the user does not
        answer `y` or `yes`, the command aborts with an error.

        Passing `--yes` or `-y` on the command line skips the prompt
        entirely.  This is equivalent to Click's `confirmation_option`
        decorator.

        Raises:
            Error if a `--yes` / `-y` argument is already registered.

        Examples:

        ```mojo
        from argmojo import Command, Argument

        var command = Command("drop", "Drop the database")
        command.add_argument(
            Argument("name", help="Database name")
            .positional().required()
        )
        command.confirmation_option()
        # Users must pass --yes (or -y) to skip the prompt:
        #   drop mydb --yes
        ```
        """
        # Guard: reject if --yes or -y is already registered.
        for i in range(len(self.arguments)):
            if self.arguments[i]._long_name == "yes":
                raise Error(
                    "confirmation_option: a '--yes' argument is already"
                    " registered"
                )
            if self.arguments[i]._short_name == "y":
                raise Error(
                    "confirmation_option: a '-y' argument is already registered"
                )
        self._confirmation_enabled = True
        self._confirmation_prompt = String("Are you sure?")
        self.add_argument(
            Argument("yes", help="Skip confirmation prompt")
            .long["yes"]()
            .short["y"]()
            .flag()
        )

    def confirmation_option[prompt: StringLiteral](mut self) raises:
        """Adds a `--yes` / `-y` flag with a custom confirmation prompt.

        Behaves like `confirmation_option()` but uses the provided
        `prompt` text instead of the default `"Are you sure?"`.

        Parameters:
            prompt: The custom prompt text to display.

        Raises:
            Error if a `--yes` / `-y` argument is already registered.

        Examples:

        ```mojo
        from argmojo import Command, Argument

        var command = Command("drop", "Drop the database")
        command.add_argument(
            Argument("name", help="Database name")
            .positional().required()
        )
        command.confirmation_option["Drop the database? This cannot be undone."]()
        ```
        """
        comptime assert (
            prompt.byte_length() > 0
        ), "confirmation_option: prompt text must not be empty"
        self.confirmation_option()
        self._confirmation_prompt = String(prompt)

    # [Mojo Miji]
    # `name` is a type parameter (StringLiteral) rather than a runtime
    # argument so that the colour name is validated at compile time.
    # This ensures developers get a compiler error for invalid colour
    # names during development, instead of end users seeing runtime
    # failures caused by a misspelled or unsupported colour.

    # ── Help & display ──

    def usage(mut self, text: String):
        """Sets a custom usage line, replacing the auto-generated one.

        By default, ArgMojo generates a usage line like::

            usage: myapp <file> [OPTIONS]

        Call this method to override it with a completely custom string.
        The string should **not** include the `usage:` prefix — it will
        be added automatically.

        Args:
            text: The custom usage text (e.g. `"myapp [-v | --version]
                [-C <path>] <command> [<arguments>]"`).

        Examples:

        ```mojo
        from argmojo import Command
        var command = Command("git", "The stupid content tracker")
        command.usage("git [-v | --version] [-C <path>] <command> [<arguments>]")
        # --help will show:
        #   usage: git [-v | --version] [-C <path>] <command> [<arguments>]
        ```
        """
        self._custom_usage = text

    def add_tip(mut self, tip: String):
        """Adds a custom tip line to the bottom of the help message.

        Each tip is printed on its own line below the built-in `--`
        separator hint, prefixed with a bold `tip:` label.  Useful for
        documenting shell idioms, environment variables, or any other
        usage notes that don't fit in argument help strings.

        Args:
            tip: The tip text to display.

        Examples:

        ```mojo
        from argmojo import Command, Argument
        var command = Command("myapp", "A sample application")
        command.add_tip("Set MYAPP_DEBUG=1 to enable debug logging.")
        command.add_tip("Config file: ~/.config/myapp/config.toml")
        ```
        """
        self._tips.append(tip)

    def header_color[name: StringLiteral](mut self):
        """Sets the colour for section headers (Usage, Arguments, Options).

        Headers are always rendered in **bold + underline**; this method
        controls only the foreground colour.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.

        Examples:

        ```mojo
        from argmojo import Command
        var command = Command("myapp", "A sample application")
        command.header_color["YELLOW"]()
        ```
        """
        self._header_color = _resolve_color[name]()

    def argument_color[name: StringLiteral](mut self):
        """Sets a single colour for ALL option and argument names in help.

        This is a convenience method that sets `program_color`,
        `short_option_color`, `long_option_color`, `value_color`,
        `positional_color`, and `command_color` to the same colour at once.
        Use the individual setters for fine-grained control.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.

        Examples:

        ```mojo
        from argmojo import Command
        var command = Command("myapp", "A sample application")
        command.argument_color["GREEN"]()
        ```
        """
        var c = _resolve_color[name]()
        self._argument_color = c
        self._program_color = c
        self._short_option_color = c
        self._long_option_color = c
        self._value_color = c
        self._positional_color = c
        self._command_color = c

    def warn_color[name: StringLiteral](mut self):
        """Sets the colour for deprecation warning messages.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.

        Examples:

        ```mojo
        from argmojo import Command
        var command = Command("myapp", "A sample application")
        command.warn_color["YELLOW"]()
        ```
        """
        self._warn_color = _resolve_color[name]()

    def error_color[name: StringLiteral](mut self):
        """Sets the colour for parse error messages.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.

        Examples:

        ```mojo
        from argmojo import Command
        var command = Command("myapp", "A sample application")
        command.error_color["MAGENTA"]()
        ```
        """
        self._error_color = _resolve_color[name]()

    def program_color[name: StringLiteral](mut self):
        """Sets the colour for the program name in the usage line.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.
        """
        self._program_color = _resolve_color[name]()

    def short_option_color[name: StringLiteral](mut self):
        """Sets the colour for short option names (e.g. `-h`, `-p`).

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.
        """
        self._short_option_color = _resolve_color[name]()

    def long_option_color[name: StringLiteral](mut self):
        """Sets the colour for long option names (e.g. `--help`, `--port`).

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.
        """
        self._long_option_color = _resolve_color[name]()

    def value_color[name: StringLiteral](mut self):
        """Sets the colour for value names / metavar (e.g. `PORT`, `<HOST>`).

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.
        """
        self._value_color = _resolve_color[name]()

    def positional_color[name: StringLiteral](mut self):
        """Sets the colour for positional argument names.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.
        """
        self._positional_color = _resolve_color[name]()

    def command_color[name: StringLiteral](mut self):
        """Sets the colour for subcommand names in the Commands section.

        Accepted colour names: `RED`, `GREEN`, `YELLOW`, `BLUE`,
        `MAGENTA`, `PINK`, `CYAN`, `WHITE`, `ORANGE`.
        Invalid names are caught at compile time.

        Parameters:
            name: The colour name.
        """
        self._command_color = _resolve_color[name]()

    # ── Shell completions ──

    def disable_default_completions(mut self):
        """Disables the built-in completion trigger entirely.

        By default, every `Command` has a built-in `--completions bash`
        (or `zsh` / `fish`) that prints a shell completion script and
        exits.  Call this method to remove that trigger completely.

        The `generate_completion()` method is still available for
        programmatic use — only the automatic trigger is removed.

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("myapp", "My CLI")
        app.disable_default_completions()
        # --completions is now an unknown option
        # but app.generate_completion["bash"]() still works
        ```
        """
        self._completions_enabled = False

    def completions_name(mut self, name: String):
        """Sets the name used for the built-in completion trigger.

        Default is `"completions"` → `--completions <shell>`.
        Change to any name you prefer:

        - `app.completions_name("autocomp")` → `--autocomp bash`
        - `app.completions_name("generate-completions")` → `--generate-completions bash`

        Combine with `completions_as_subcommand()` to use as a subcommand:

        - `app.completions_name("comp")` + `app.completions_as_subcommand()`
          → `myapp comp bash`

        Args:
            name: The new trigger name (without `--` prefix).

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("myapp", "My CLI")
        app.completions_name("autocomp")
        # Now: myapp --autocomp bash
        ```
        """
        self._completions_name = name

    def completions_as_subcommand(mut self):
        """Switches the built-in completion trigger from an option to a subcommand.

        Default behaviour: ``myapp --completions bash``
        After calling this: ``myapp completions bash``

        Combine with ``completions_name()`` to customise the subcommand name:

        ```mojo
        from argmojo import Command
        var app = Command("decimo", "CLI calculator based on decimo")
        app.completions_name("comp")
        app.completions_as_subcommand()
        # → myapp comp bash
        ```

        The subcommand is auto-registered when ``parse()`` runs. It does
        **not** appear in help output by default (like the ``help``
        subcommand). The auto-registered subcommand takes one positional
        argument (the shell name) and handles printing + exiting.
        """
        self._completions_is_subcommand = True

    # ===------------------------------------------------------------------=== #
    # Private output helpers
    # ===------------------------------------------------------------------=== #

    @staticmethod
    def _no_color_env() -> Bool:
        """Returns True when the ``NO_COLOR`` environment variable is set.

        Follows the `no-color.org <https://no-color.org/>`_ standard:
        any value (including empty string) counts as "set".  Only a
        genuinely *unset* variable returns ``False``.

        Implementation note: we use a long, printable sentinel as the
        ``getenv`` default.  If the returned value differs from the
        sentinel, ``NO_COLOR`` is set (even to an empty string).  A raw
        null-byte sentinel (``"\x00"``) cannot be used because the Mojo
        compiler on Linux crashes when it encounters one during
        ``mojo package``.

        Returns:
            True if ``NO_COLOR`` is set (to any value), False otherwise.
        """
        comptime _SENTINEL = "__ARGMOJO_NO_COLOR_UNSET_SENTINEL__"
        return getenv("NO_COLOR", _SENTINEL) != _SENTINEL

    def _warn(self, msg: String):
        """Prints a coloured warning message to stderr."""
        if Self._no_color_env():
            print("warning: " + msg, file=stderr)
        else:
            print(self._warn_color + "warning: " + msg + _RESET, file=stderr)

    def _preprocess_cjk_arguments(self, mut arguments: List[String]):
        """Applies fullwidth and CJK punctuation auto-correction to *arguments*.

        Two passes:
        1. Fullwidth → halfwidth (``U+FF01``–``U+FF5E``, ``U+3000``).
        2. CJK punctuation substitution (e.g. em-dash ``U+2014`` → ``-``).

        Each pass is skipped when the corresponding disable flag is set.
        Warnings are emitted for every corrected option token.
        """
        # Pass 1: fullwidth → halfwidth.
        if not self._disable_fullwidth_correction:
            var corrected_arguments = List[String]()
            corrected_arguments.append(arguments[0])  # preserve argv[0]
            for _fw_i in range(1, len(arguments)):
                var token = arguments[_fw_i]
                if _has_fullwidth_chars(token):
                    var parts = _split_on_fullwidth_spaces(token)
                    for _fw_j in range(len(parts)):
                        var corrected = parts[_fw_j]
                        if corrected.startswith("-"):
                            self._warn(
                                String(
                                    "detected full-width characters in '",
                                    token,
                                    "', auto-corrected to '",
                                    corrected,
                                    "'",
                                )
                            )
                        corrected_arguments.append(corrected)
                else:
                    corrected_arguments.append(token)
            arguments = corrected_arguments^

        # Pass 2: CJK punctuation (e.g. em-dash → hyphen-minus).
        if not self._disable_punctuation_correction:
            var punc_arguments = List[String]()
            punc_arguments.append(arguments[0])
            for _pi in range(1, len(arguments)):
                var token = arguments[_pi]
                var corrected = _correct_cjk_punctuation(token)
                if corrected != token and corrected.startswith("-"):
                    self._warn(
                        String(
                            "detected CJK punctuation in '",
                            token,
                            "', auto-corrected to '",
                            corrected,
                            "'",
                        )
                    )
                    punc_arguments.append(corrected)
                else:
                    punc_arguments.append(token)
            arguments = punc_arguments^

    def _error(self, msg: String) raises:
        """Prints a coloured error message to stderr then raises.

        All parse-time errors funnel through this method so that callers
        of both ``parse()`` and ``parse_arguments()`` always see coloured output
        while tests can still catch the raised ``Error`` normally.
        The command name is included in the stderr output so that errors
        from subcommands show the full path (e.g. ``app search: ...``).
        """
        if Self._no_color_env():
            print(
                "error: " + self.name + ": " + msg,
                file=stderr,
            )
        else:
            print(
                self._error_color + "error: " + self.name + ": " + msg + _RESET,
                file=stderr,
            )
        raise Error(msg)

    def _error_with_usage(self, msg: String) raises:
        """Prints a coloured error with a usage hint and help tip, then raises.

        Used for validation errors (missing required arguments, too many positionals)
        where showing the usage line helps the user understand what is expected.
        """
        if Self._no_color_env():
            print(
                "error: " + self.name + ": " + msg,
                file=stderr,
            )
        else:
            print(
                self._error_color + "error: " + self.name + ": " + msg + _RESET,
                file=stderr,
            )
        print(
            "\n" + self._plain_usage(),
            file=stderr,
        )
        print(
            "For more information, try '" + self.name + " --help'.",
            file=stderr,
        )
        raise Error(msg)

    def _plain_usage(self) -> String:
        """Returns a plain-text usage line (no ANSI colours).

        Example output: ``usage: git clone <repository> [directory] [OPTIONS]``
        """
        if self._custom_usage:
            return String("usage: ") + self._custom_usage
        var s = String("usage: ") + self.name
        for i in range(len(self.arguments)):
            if (
                self.arguments[i]._is_positional
                and not self.arguments[i]._is_hidden
            ):
                var display = self.arguments[i].name
                if self.arguments[i]._is_remainder:
                    display += "..."
                if self.arguments[i]._is_required:
                    s += String(" <", display, ">")
                else:
                    s += String(" [", display, "]")
        var has_subcommands = False
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                has_subcommands = True
                break
        if has_subcommands:
            s += " <COMMAND>"
        s += " [OPTIONS]"
        return s

    def _colored_usage(self) -> String:
        """Returns a coloured usage line for error output.

        Uses the command's colour settings but with a lighter style than
        help output — the ``usage:`` label uses ``_header_color`` without
        bold/underline, matching the subdued diagnostic style of pixi/cargo.
        Falls back to plain usage when ``NO_COLOR`` is set.

        Example output: ``usage: prog <COMMAND> [OPTIONS]`` with colours.
        """
        if Self._no_color_env():
            return self._plain_usage()

        var hc = self._header_color
        var pc = self._program_color
        var posc = self._positional_color
        var lc = self._long_option_color
        var rc = _RESET

        if self._custom_usage:
            return hc + "usage:" + rc + " " + self._custom_usage

        var s = String(hc, "usage:", rc, " ", pc, self.name, rc)
        for i in range(len(self.arguments)):
            if (
                self.arguments[i]._is_positional
                and not self.arguments[i]._is_hidden
            ):
                var display = self.arguments[i].name
                if self.arguments[i]._is_remainder:
                    display += "..."
                if self.arguments[i]._is_required:
                    s += String(" ", posc, "<", display, ">", rc)
                else:
                    s += String(" ", posc, "[", display, "]", rc)
        var has_subcommands = False
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                has_subcommands = True
                break
        if has_subcommands:
            s += String(" ", posc, "<COMMAND>", rc)
        s += String(" ", lc, "[OPTIONS]", rc)
        return s

    # ===------------------------------------------------------------------=== #
    # Auto-dispatch: set_run_function / execute
    # ===------------------------------------------------------------------=== #

    def set_run_function(
        mut self, handler: def(ParseResult) thin raises -> None
    ):
        """Registers a run function for auto-dispatch via ``execute()``.

        When ``execute()`` is called, the command tree is parsed and the
        matching handler is invoked automatically — no manual ``if/elif``
        dispatch is needed.

        The handler receives the ``ParseResult`` for the command it is
        attached to.  For a root command without subcommands, that is the
        full result; for a subcommand, it is the sub-result obtained via
        ``get_subcommand_result()``.

        Args:
            handler: A function ``def (ParseResult) thin raises -> None``
                to call when this command is selected.

        Examples:

        ```mojo
        from argmojo import Command, Argument, ParseResult

        def handle_build(result: ParseResult) raises -> None:
            print("Building target: " + result.get_string("target"))

        def main() raises:
            var app = Command("app", "My CLI")
            var build = Command("build", "Build the project")
            build.add_argument(
                Argument("target", help="Build target").positional()
            )
            build.set_run_function(handle_build)
            app.add_subcommand(build^)
            app.execute()
        ```
        """
        self._run_function = handler

    def execute(self) raises:
        """Parses ``sys.argv()`` and auto-dispatches to the appropriate run
        function.

        Walks the subcommand chain from root to leaf, finds the deepest
        command with a matching subcommand, and invokes its ``_run_function``
        handler.  If no handler is registered on the matched command, an
        error is raised.

        This method combines ``parse()`` + dispatch in a single call,
        replacing the common pattern::

            var result = app.parse()
            if result.subcommand == "build":
                handle_build(result.get_subcommand_result())
            elif result.subcommand == "test":
                handle_test(result.get_subcommand_result())

        with simply::

            app.execute()

        Raises:
            Error if no run function is registered for the resolved command.
        """
        var result = self.parse()
        self._dispatch(result)

    def _execute_with_arguments(self, raw_tokens: List[String]) raises:
        """Parses the given argument list and auto-dispatches to the
        appropriate run function.

        This is a **testing helper** that accepts an explicit argument
        list instead of reading from ``sys.argv()``.  In tests you
        cannot control the real command line, so pass the arguments
        directly:

            var arguments: List[String] = ["app", "build", "mylib"]
            app._execute_with_arguments(arguments)

        The leading underscore marks this method as internal.  Production
        code should call ``execute()``; only test code should call this.

        **Difference from ``execute()``:** ``execute()`` calls ``parse()``
        which catches parse errors and calls ``exit(2)``; this method
        calls ``parse_arguments()`` which **raises** on parse errors,
        making it suitable for tests that need to catch and inspect errors.

        Args:
            raw_tokens: The raw token strings (including program name at
                index 0).

        Raises:
            Error if parsing fails or no run function is registered for the
            resolved command.
        """
        var result = self.parse_arguments(raw_tokens)
        self._dispatch(result)

    def _dispatch(self, result: ParseResult) raises:
        """Walks the subcommand chain and invokes the matching run function.

        Internal auto-dispatch.  Delegates to ``_dispatch_with_path`` with
        the root command name as the initial path segment.

        Args:
            result: The ParseResult from parsing.

        Raises:
            Error if the resolved command has no run function registered.
        """
        self._dispatch_with_path(result, self.name)

    def _dispatch_with_path(
        self, result: ParseResult, command_path: String
    ) raises:
        """Walks the subcommand chain using a fully-qualified command path.

        Uses the accumulated ``command_path`` in error messages so that
        nested failures include the full command path (e.g.
        ``"app remote add"`` instead of just ``"add"``).

        When a command has subcommands but no registered handler and no
        subcommand was selected, help is printed instead of raising —
        matching Cobra's behaviour for grouping commands.

        Args:
            result: The ParseResult from parsing.
            command_path: The resolved command path up to ``self``.

        Raises:
            Error if the resolved command has no run function registered.
        """
        if result.subcommand != "":
            # Find the matching subcommand and recurse.
            for i in range(len(self.subcommands)):
                if self.subcommands[i].name == result.subcommand:
                    var subcommand_path = result.subcommand
                    if command_path != "":
                        subcommand_path = String(
                            command_path, " ", result.subcommand
                        )
                    if result.has_subcommand_result():
                        self.subcommands[i]._dispatch_with_path(
                            result.get_subcommand_result(), subcommand_path
                        )
                    else:
                        # Invariant: the parser always creates a child
                        # ParseResult when a subcommand is matched.
                        raise Error(
                            String(
                                "Missing parse result for subcommand '",
                                subcommand_path,
                                "'",
                            )
                        )
                    return
            var missing_path = result.subcommand
            if command_path != "":
                missing_path = String(command_path, " ", result.subcommand)
            raise Error(
                String("No matching subcommand for '", missing_path, "'")
            )
        # No subcommand — execute this command's handler.
        if self._run_function:
            self._run_function.value()(result)
        elif len(self.subcommands) > 0:
            # Grouping command with no handler — show help (Cobra behaviour).
            print(self._generate_help())
        else:
            raise Error(
                String(
                    "No run function registered for command '",
                    command_path,
                    "'",
                )
            )

    # ===------------------------------------------------------------------=== #
    # Public parse methods
    # ===------------------------------------------------------------------=== #

    def parse(self) raises -> ParseResult:
        """Parses command-line arguments from ``sys.argv()``.

        Errors from parsing (missing/invalid arguments, validation failures)
        are printed in colour to stderr and the process exits with code 2.
        This matches the behaviour of Python's ``argparse``.

        Use ``parse_arguments()`` directly if you want to catch errors yourself.

        Returns:
            A ParseResult containing all parsed values.

        Raises:
            Error if an unexpected internal error occurs while parsing
            (ordinary parse errors are handled internally and exit with
            code 2).
        """
        # [Mojo Miji]
        # The result of `argv()` is called "tokens" in argmojo.
        # This is because they consist not only the "arguments" defined by
        # argmojo, but also the "values" that will be consumed by those
        # arguments.
        # Thus, a more precise name is "token" rather than "args".
        # This is anological to a programming language parser, where the `argv`
        # function scans the raw input line and produces a list of "tokens" that
        # are then parsed by argmojo's parsing logic.
        # In that sense, `argv()` is more like a "scanner" or "lexer" while
        # argmojo is more like a "parser".
        var raw_variadic_tokens = argv()
        var raw_tokens = List[String]()
        for i in range(len(raw_variadic_tokens)):
            raw_tokens.append(String(raw_variadic_tokens[i]))
        try:
            return self.parse_arguments(raw_tokens)
        except:
            # Error message was already printed to stderr by _error().
            exit(2)

    def parse_arguments(self, raw_tokens: List[String]) raises -> ParseResult:
        """Parses the given argument list.

        The first element, e.g., ``argv[0]``, is expected to be the program name
        and is skipped.

        Args:
            raw_tokens: The raw token strings (including program name at index 0).

        Returns:
            A ParseResult containing all parsed values.

        Raises:
            Error on invalid or missing arguments.

        Notes:

        The modifier for ``self`` is ``read`` but not ``mut``. This ensures that the
        parsing process does not mutate the Command instance itself, which
        prevents contamination and conflicts between multiple parses, e.g.,
        in testing scenarios, REPL usage, and autocompletion.

        For a step-by-step description of the parsing algorithm — including
        the exact match order of every branch, which errors each step can
        raise, and the post-parse validation phases — see
        ``docs/parsing_algorithm.md``.
        """

        var result = ParseResult()

        # Expand response files if enabled.
        var tokens_to_parse = raw_tokens.copy()
        if self._response_file_prefix.byte_length() > 0:
            tokens_to_parse = _expand_response_files(
                raw_tokens,
                self._response_file_prefix,
                self._response_file_max_depth,
                self.name,
            )

        # === PARSING PHASE === #
        # Delegate the lexing/dispatch loop to the shared implementation.
        self._run_parse_loop(tokens_to_parse, result, False)

        # === POST-PARSE PHASE === #
        # The order below is load-bearing; each step depends on the last.
        #
        # 1. Implications first, so an argument implied by something the user
        #    typed already has its value before anything asks whether it is
        #    missing.
        # 2. Prompting before defaults: `.prompt()` skips any argument that
        #    already has a value, so filling defaults first would mean an
        #    argument carrying both `.prompt()` and `.default()` is never
        #    prompted at all.  With this order the default is what the user
        #    gets by answering with an empty line.
        # 3. Implications again, because a prompt answer is user input and can
        #    trigger a rule the first pass could not see.
        # 4. Defaults last among the value-filling steps.  Nothing after them
        #    treats a value as user input, which is exactly the point: a
        #    default must never fire an implication or satisfy a group.
        self._apply_implications(result)
        self._prompt_missing_arguments(result)
        self._apply_implications(result)
        self._apply_defaults(result)
        self._confirm(result)
        self._validate(result)

        return result^

    def parse_known_arguments(
        self, raw_tokens: List[String]
    ) raises -> ParseResult:
        """Parses known arguments, collecting unrecognised ones.

        Behaves like ``parse_arguments()`` but does **not** error on
        unknown options.  Instead, unrecognised tokens are stored in the
        result and can be retrieved via ``result.get_unknown_arguments()``.

        This is useful for wrapper CLIs that forward unknown flags to
        another tool, or for incremental/phased parsing.

        Args:
            raw_tokens: The raw token strings (including program name at
                index 0).

        Returns:
            A ParseResult whose ``get_unknown_arguments()`` contains any
            tokens that did not match a registered argument.

        Raises:
            Error on validation failures (required arguments, groups, etc.)
            — only *unknown-option* errors are suppressed.


        Notes:

        Unknown options using ``=`` syntax (e.g. ``--color=auto``) are
        captured as a single token in the unknown list.  For space-
        separated syntax (``--color auto``), only ``--color`` is
        recorded as unknown; ``auto`` flows to positional arguments
        because the parser cannot determine whether the unknown option
        takes a value.  Prefer ``=`` syntax when forwarding unknown
        options reliably.
        """
        var result = ParseResult()
        var tokens_to_parse = raw_tokens.copy()

        # Shared lex/dispatch loop (collect_unknown=True suppresses
        # unknown-option errors and routes them to ``_unknown_arguments``).
        self._run_parse_loop(tokens_to_parse, result, True)

        # Post-parse: implications, defaults, validation — the same order as
        # ``parse_arguments`` so that both entry points agree on what counts
        # as user input.  Prompting and confirmation are intentionally
        # skipped: callers of ``parse_known_arguments`` typically forward
        # unknown options to a downstream tool and should not be interrupted.
        self._apply_implications(result)
        self._apply_defaults(result)
        self._validate(result)

        return result^

    # ===------------------------------------------------------------------=== #
    # Parsing sub-methods (extracted from parse_arguments for readability)
    # ===------------------------------------------------------------------=== #

    def _run_parse_loop(
        self,
        mut tokens_to_parse: List[String],
        mut result: ParseResult,
        collect_unknown: Bool,
    ) raises:
        """Shared lexing/dispatch loop used by both ``parse_arguments`` and
        ``parse_known_arguments``.

        See ``docs/parsing_algorithm.md`` for the full step-by-step
        description, including the exact match order of every branch
        and the errors each step can raise.

        When ``collect_unknown`` is True, an unrecognised long/short
        option is appended to ``result._unknown_arguments`` instead of
        being routed through the option parsers. The decision is made
        up-front by ``_is_known_option``: tokens that *do* match a
        registered option are dispatched to the regular parser, so
        real parse errors on known options (missing required value,
        invalid choice, ambiguous prefix, ...) still propagate. This
        is the only behavioural difference between ``parse_arguments``
        and ``parse_known_arguments``.

        Validation (defaults, implications, prompting, confirmation,
        constraint checks) is **not** performed here — callers run
        whatever post-parse phases they need.
        """
        # An empty list has no argv[0]; parse it as the bare program name.
        if len(tokens_to_parse) == 0:
            tokens_to_parse.append(self.name)

        # ── CJK auto-correction (fullwidth + punctuation) ───────────
        self._preprocess_cjk_arguments(tokens_to_parse)

        # Register positional argument names in order.
        for i in range(len(self.arguments)):
            if self.arguments[i]._is_positional:
                result._positional_names.append(self.arguments[i].name)

        # Show help when invoked with no arguments (if enabled).
        if self._help_on_no_arguments and len(tokens_to_parse) <= 1:
            print(self._generate_help())
            exit(0)

        # Cache the remainder positional slot (if any).
        var remainder_pos_idx = self._find_remainder_slot()

        # Skip argv[0] and start from argv[1].
        var i: Int = 1
        var stop_parsing_options = False

        while i < len(tokens_to_parse):
            var token = tokens_to_parse[i]

            # Handle "--" stop marker.
            if token == "--" and not stop_parsing_options:
                stop_parsing_options = True
                i += 1
                continue

            if stop_parsing_options:
                result._positionals.append(token)
                i += 1
                continue

            # Remainder mode: once the current positional slot is the
            # remainder slot, swallow ALL remaining tokens verbatim.
            # This sits above the --help/--version branches on purpose: a
            # remainder is meant to forward the tail of the command line
            # untouched, so those tokens must not be intercepted.  When the
            # remainder is the first positional the condition is true from
            # the start, and the command has no help flag at all — see
            # `Argument.remainder()`.
            if (
                remainder_pos_idx >= 0
                and len(result._positionals) >= remainder_pos_idx
            ):
                result._positionals.append(token)
                i += 1
                continue

            # --help / -h / -?
            if token == "--help" or token == "-h" or token == "-?":
                print(self._generate_help())
                exit(0)

            # --version / -V
            if token == "--version" or token == "-V":
                print(self.name + " " + self.version)
                exit(0)

            # Built-in --<completions_name> <shell> (long-option form).
            if (
                self._completions_enabled
                and not self._completions_is_subcommand
                and token == "--" + self._completions_name
            ):
                if i + 1 < len(tokens_to_parse):
                    i += 1
                    var shell_argument = tokens_to_parse[i]
                    try:
                        print(self.generate_completion(shell_argument))
                    except e:
                        self._error(String(e))
                        exit(2)
                    exit(0)
                else:
                    self._error(
                        String(
                            "--",
                            self._completions_name,
                            " requires a shell name: bash, zsh, or fish",
                        )
                    )
                    exit(2)

            # ── allow_hyphen_values ─────────────────────────────────
            # If the next positional slot accepts dash-prefixed tokens
            # and this token is NOT a known option, consume as positional.
            if token.startswith("-") and token.byte_length() > 1:
                var _ahv_consumed = False
                var _ahv_slot = len(result._positionals)
                if _ahv_slot < len(result._positional_names):
                    var _ahv_name = result._positional_names[_ahv_slot]
                    for _ai in range(len(self.arguments)):
                        if (
                            self.arguments[_ai].name == _ahv_name
                            and self.arguments[_ai]._allow_hyphen_values
                        ):
                            if not self._is_known_option(token):
                                result._positionals.append(token)
                                i += 1
                                _ahv_consumed = True
                            break
                if _ahv_consumed:
                    continue

            # Long option: --key, --key=value, --key value.
            if token.startswith("--"):
                # In `collect_unknown` mode, only *unrecognised* long
                # options are diverted into `_unknown_arguments`; real
                # parse errors on *known* options (missing required value,
                # ambiguous prefix, invalid choice, ...) must still raise
                # so that callers can surface them. This matches the
                # docstring of `parse_known_arguments`.
                if collect_unknown and not self._is_known_option(token):
                    result._unknown_arguments.append(token)
                    i += 1
                else:
                    i = self._parse_long_option(tokens_to_parse, i, result)
                continue

            # Short option: -k, -k value, -abc, -ofile.txt.
            if token.startswith("-") and token.byte_length() > 1:
                # Negative-number detection (argparse-style).
                if _looks_like_number(token):
                    var has_digit_short = False
                    for _ni in range(len(self.arguments)):
                        var sn = self.arguments[_ni]._short_name
                        if sn >= "0" and sn <= "9":
                            has_digit_short = True
                            break
                    if self._allow_negative_numbers or not has_digit_short:
                        result._positionals.append(token)
                        i += 1
                        continue
                # Negative-expression detection.
                if (
                    self._allow_negative_expressions
                    and not self._is_known_option(token)
                ):
                    result._positionals.append(token)
                    i += 1
                    continue
                # Short option dispatch. As with long options, the
                # ``collect_unknown`` mode only diverts *unrecognised*
                # short options to ``_unknown_arguments``; real parse
                # errors on known shorts (e.g. missing required value)
                # still raise.
                var key = String(token[byte=1:])
                # An unrecognised short option is one whose leading
                # character is not a registered short. ``_is_known_option``
                # handles single-char and merged forms (``-abc``,
                # ``-ofile``) the same way: it inspects the first char.
                if collect_unknown and not self._is_known_option(token):
                    result._unknown_arguments.append(token)
                    i += 1
                elif key.byte_length() == 1:
                    i = self._parse_short_single(
                        key, tokens_to_parse, i, result
                    )
                else:
                    i = self._parse_short_merged(
                        key, tokens_to_parse, i, result
                    )
                continue

            # Built-in completions subcommand (subcommand form).
            if (
                self._completions_enabled
                and self._completions_is_subcommand
                and token == self._completions_name
            ):
                if i + 1 < len(tokens_to_parse):
                    i += 1
                    var shell_argument = tokens_to_parse[i]
                    try:
                        print(self.generate_completion(shell_argument))
                    except e:
                        self._error(String(e))
                        exit(2)
                    exit(0)
                else:
                    self._error(
                        self._completions_name
                        + " requires a shell name: bash, zsh, or fish"
                    )
                    exit(2)

            # Subcommand dispatch (or fall through to positional).
            if len(self.subcommands) > 0:
                var new_i = self._dispatch_subcommand(
                    token, tokens_to_parse, i, result
                )
                if new_i >= 0:
                    i = new_i
                    continue

            result._positionals.append(token)
            i += 1

        # Record which positional slots the user actually filled.  Slot `k`
        # belongs to `_positional_names[k]`; tokens past the last named slot
        # belong to the remainder positional, whose own slot is already
        # marked.  `_apply_defaults` pads `_positionals` with empty strings
        # later on, which is why provenance has to be captured here.
        for k in range(len(result._positionals)):
            if k < len(result._positional_names):
                # A temporary breaks the aliasing between the mutable `result`
                # and the name borrowed out of its own list.
                var pos_name = result._positional_names[k]
                result._mark_provided(pos_name)

    def _parse_long_option(
        self, raw_tokens: List[String], start: Int, mut result: ParseResult
    ) raises -> Int:
        """Parses a long option token (``--key``, ``--key=value``, ``--no-X``).

        Handles exact match, prefix matching, negation (``--no-X``),
        count flags, boolean flags, nargs, value-taking options,
        append/collect, map, delimiter splitting, and deprecation
        warnings.

        Args:
            raw_tokens: The full token list.
            start: Index of the current ``--key`` token.
            result: The ParseResult to store into.

        Returns:
            The index of the next token to process.
        """
        var i = start
        var token = raw_tokens[i]
        var key = String(token[byte=2:])  # strip leading "--"
        var value = String("")
        var has_eq = False

        # Check for --key=value format.
        if case .some(eq_pos) = key.find("="):
            # Split into key and value parts.
            value = String(key[byte = eq_pos + 1 :])
            var key_part = String(key[byte=:eq_pos])
            key = key_part^
            has_eq = True

        # An empty name (`--` followed by nothing but `=value`) matches no
        # option. Without this guard the lookup below compares against
        # `_long_name == ""`, which is true for every positional and every
        # short-only option, so `--=x` would silently bind to one of them.
        if key.byte_length() == 0:
            self._error(
                String("Invalid option '", token, "': missing option name")
            )

        # Check for --no-X negation pattern (with prefix matching).
        var is_negation = False
        if key.startswith("no-") and key.byte_length() > 3 and not has_eq:
            var base_key = String(key[byte=3:])
            # Exact match first.
            for idx in range(len(self.arguments)):
                if (
                    self.arguments[idx]._long_name == base_key
                    and self.arguments[idx]._is_negatable
                ):
                    is_negation = True
                    key = base_key
                    break
            # Prefix match if no exact match found.
            if not is_negation:
                var neg_candidates = List[String]()
                var neg_idx: Int = -1
                for idx in range(len(self.arguments)):
                    if (
                        self.arguments[idx]._long_name
                        and self.arguments[idx]._long_name.startswith(base_key)
                        and self.arguments[idx]._is_negatable
                    ):
                        neg_candidates.append(self.arguments[idx]._long_name)
                        neg_idx = idx
                if len(neg_candidates) == 1:
                    is_negation = True
                    key = self.arguments[neg_idx]._long_name
                elif len(neg_candidates) > 1:
                    var opts = String("")
                    for j in range(len(neg_candidates)):
                        if j > 0:
                            opts += ", "
                        opts += String("'--no-", neg_candidates[j], "'")
                    self._error(
                        String(
                            "Ambiguous option '--no-",
                            base_key,
                            "' could match: ",
                            opts,
                        )
                    )

        var matched_idx = self._find_index_by_long(key)
        ref matched = self.arguments[matched_idx]
        # Emit deprecation warning if applicable.
        if matched._deprecated_msg:
            self._warn(
                String("'--", key, "' is deprecated: ", matched._deprecated_msg)
            )
        if is_negation:
            result._flags[matched.name] = False
            result._mark_provided(matched.name)
        elif matched._is_count and not has_eq:
            Self._increment_count(matched.name, result)
        elif matched._is_flag and not has_eq:
            result._flags[matched.name] = True
            result._mark_provided(matched.name)
        elif matched._is_count:
            # `--verbose=3` would otherwise be stored as a string that
            # `get_count` never reads; a count is set by repetition.
            self._error(
                String(
                    "Option '--",
                    key,
                    "' is a counter and does not take a value; repeat it",
                    " instead",
                )
            )
        elif matched._is_flag:
            # `--flag=VALUE`: accept an explicit boolean, reject anything
            # else rather than storing it as a string.
            if not _is_bool_literal(value):
                self._error(
                    String(
                        "Option '--",
                        key,
                        "' is a flag; it takes no value or a boolean",
                        " (true/false, yes/no, on/off, 1/0), got '",
                        value,
                        "'",
                    )
                )
            result._flags[matched.name] = _parse_bool_literal(value)
            result._mark_provided(matched.name)
        elif matched._number_of_values > 0:
            # nargs: consume exactly N values.
            if has_eq:
                self._error(
                    String(
                        "Option '--",
                        key,
                        "' takes ",
                        String(matched._number_of_values),
                        " values; '=' syntax is not supported",
                    )
                )
            i = self._consume_nargs(matched, raw_tokens, i, "--" + key, result)
        else:
            if not has_eq:
                if matched._require_equals:
                    if matched._has_default_if_no_value:
                        # No '=' given — use default-if-no-value.
                        value = matched._default_if_no_value
                    else:
                        self._error(
                            String(
                                "Option '--",
                                key,
                                "' requires '=' syntax (use --",
                                key,
                                "=VALUE)",
                            )
                        )
                else:
                    i += 1
                    if i >= len(raw_tokens):
                        self._error(
                            String("Option '--", key, "' requires a value")
                        )
                    self._reject_option_as_value(
                        matched, "--" + key, raw_tokens[i]
                    )
                    value = raw_tokens[i]
            self._store_scalar_value(matched, value, result)
        i += 1
        return i

    def _parse_short_single(
        self,
        key: String,
        raw_tokens: List[String],
        start: Int,
        mut result: ParseResult,
    ) raises -> Int:
        """Parses a single-character short option (``-k``, ``-k value``).

        Args:
            key: The short option character (without ``-``).
            raw_tokens: The full token list.
            start: Index of the current ``-k`` token.
            result: The ParseResult to store into.

        Returns:
            The index of the next token to process.
        """
        var i = start
        var matched_idx = self._find_index_by_short(key)
        ref matched = self.arguments[matched_idx]
        # Emit deprecation warning if applicable.
        if matched._deprecated_msg:
            self._warn(
                String("'-", key, "' is deprecated: ", matched._deprecated_msg)
            )
        if matched._is_count:
            Self._increment_count(matched.name, result)
        elif matched._is_flag:
            result._flags[matched.name] = True
            result._mark_provided(matched.name)
        elif matched._number_of_values > 0:
            # nargs: consume exactly N values.
            i = self._consume_nargs(matched, raw_tokens, i, "-" + key, result)
        else:
            var val: String
            if matched._has_default_if_no_value:
                # No value given — use default-if-no-value.
                val = matched._default_if_no_value
            else:
                i += 1
                if i >= len(raw_tokens):
                    self._error(String("Option '-", key, "' requires a value"))
                self._reject_option_as_value(matched, "-" + key, raw_tokens[i])
                val = raw_tokens[i]
            self._store_scalar_value(matched, val, result)
        i += 1
        return i

    def _parse_short_merged(
        self,
        key: String,
        raw_tokens: List[String],
        start: Int,
        mut result: ParseResult,
    ) raises -> Int:
        """Parses merged short flags or an attached short value.

        Merged flags: ``-abc`` expands to ``-a -b -c``.
        Attached value: ``-ofile.txt`` means ``-o file.txt``.

        The first character determines the strategy: if it is a flag,
        the entire string is treated as merged flags (with the last
        character potentially taking a value).  Otherwise the rest of
        the string is the attached value.

        Args:
            key: The characters after ``-`` (e.g., ``"abc"`` from ``-abc``).
            raw_tokens: The full token list.
            start: Index of the current token.
            result: The ParseResult to store into.

        Returns:
            The index of the next token to process.
        """
        var i = start
        var first_char = String(key[byte = 0 : _char_byte_len(key, 0)])
        var first_match_idx = self._find_index_by_short(first_char)
        ref first_match = self.arguments[first_match_idx]

        if first_match._is_flag:
            # First char is a flag — treat entire string as merged
            # flags, except the last char which may take a value.
            var j: Int = 0
            while j < key.byte_length():
                var ch_len = _char_byte_len(key, j)
                var ch = String(key[byte = j : j + ch_len])
                var m_idx = self._find_index_by_short(ch)
                ref m = self.arguments[m_idx]
                # Emit deprecation warning if applicable.
                if m._deprecated_msg:
                    self._warn(
                        String("'-", ch, "' is deprecated: ", m._deprecated_msg)
                    )
                if (m._is_count or m._is_flag) and key.find("=", j) == Optional(
                    j + 1
                ):
                    self._error(
                        String(
                            "Option '-",
                            ch,
                            "' does not take a value; '=' is not allowed here",
                        )
                    )
                if m._is_count:
                    Self._increment_count(m.name, result)
                    j += 1
                elif m._is_flag:
                    result._flags[m.name] = True
                    result._mark_provided(m.name)
                    j += 1
                elif m._number_of_values > 0:
                    # nargs in merged flags: rest of string is
                    # ignored; consume N values from argv.
                    i = self._consume_nargs(m, raw_tokens, i, "-" + ch, result)
                    j = key.byte_length()  # break
                else:
                    # This char takes a value — rest of string is
                    # the value.
                    var val = String(key[byte = j + 1 :])
                    if val.byte_length() == 0:
                        if m._has_default_if_no_value:
                            # No value given — use default-if-no-value,
                            # don't consume next token.
                            val = m._default_if_no_value
                        else:
                            i += 1
                            if i >= len(raw_tokens):
                                self._error(
                                    String(
                                        "Option '-", ch, "' requires a value"
                                    )
                                )
                            self._reject_option_as_value(
                                m, "-" + ch, raw_tokens[i]
                            )
                            val = raw_tokens[i]
                    self._store_scalar_value(m, val, result)
                    j = key.byte_length()  # break
        else:
            # First char takes a value — rest of string is the
            # attached value (e.g., -ofile.txt).
            # Emit deprecation warning if applicable.
            if first_match._deprecated_msg:
                self._warn(
                    String(
                        "'-",
                        first_char,
                        "' is deprecated: ",
                        first_match._deprecated_msg,
                    )
                )
            if first_match._number_of_values > 0:
                # nargs: consume N values from argv (ignore attached).
                i = self._consume_nargs(
                    first_match, raw_tokens, i, "-" + first_char, result
                )
            else:
                var val = String(key[byte=1:])
                self._store_scalar_value(first_match, val, result)
        i += 1
        return i

    def _subcommand_for_dispatch(self, sub_idx: Int, canon: String) -> Command:
        """Returns a copy of a subcommand, ready to parse or show its help.

        The copy is named by its full path ("app sub"), so its help and errors
        say "app sub", and it holds the parent's persistent arguments, so they
        are recognised wherever the user places them on the line.

        Args:
            sub_idx: The index of the subcommand in ``self.subcommands``.
            canon: The subcommand's canonical name.

        Returns:
            The prepared copy.
        """
        var child_copy = self.subcommands[sub_idx].copy()
        child_copy.name = String(self.name, " ", canon)
        # The tokens were already expanded here; expanding them again in
        # the child would read `@@x` (now `@x`) as a file reference.
        if (
            self._response_file_prefix.byte_length() > 0
            and child_copy._response_file_prefix == self._response_file_prefix
        ):
            child_copy._response_file_prefix = String("")
        for _pi in range(len(self.arguments)):
            if not self.arguments[_pi]._is_persistent:
                continue
            # Skip injection when the child declares the same argument
            # itself: appending here bypasses `add_argument`, so a
            # duplicate would survive as far as help output and prefix
            # matching.  Registration-time checks in `add_argument` and
            # `add_subcommand` normally prevent this; paths that copy
            # commands around (e.g. `add_parent`) can still reach it.
            var already_owned = False
            for _ci in range(len(child_copy.arguments)):
                ref ca = child_copy.arguments[_ci]
                if (
                    ca.name == self.arguments[_pi].name
                    or (
                        ca._long_name
                        and ca._long_name == self.arguments[_pi]._long_name
                    )
                    or (
                        ca._short_name
                        and ca._short_name == self.arguments[_pi]._short_name
                    )
                ):
                    already_owned = True
                    break
            if not already_owned:
                child_copy.arguments.append(self.arguments[_pi].copy())
        return child_copy^

    def _dispatch_subcommand(
        self,
        token: String,
        raw_tokens: List[String],
        i: Int,
        mut result: ParseResult,
    ) raises -> Int:
        """Attempts to dispatch to a matching subcommand.

        If a subcommand matches, it builds a child argv, injects
        persistent arguments, parses via the child's ``parse_arguments()``,
        and performs bidirectional sync of persistent values.

        Args:
            token: The current token (potential subcommand name).
            raw_tokens: The full token list.
            i: Index of the current token.
            result: The ParseResult to store into.

        Returns:
            The index of the next token to process if a subcommand was
            dispatched (typically ``len(raw_tokens)``), or ``-1`` if no
            subcommand matched and the caller should fall through to
            positional argument handling.
        """
        # Exact subcommand (name or alias) match → dispatch.
        var sub_idx = self._find_subcommand(token)
        if sub_idx >= 0:
            # Resolve canonical name (alias → real name).
            var canon = self.subcommands[sub_idx].name
            # Build child argv: ["parent sub", remaining tokens...].
            var child_argv = List[String]()
            child_argv.append(self.name + " " + canon)
            for k in range(i + 1, len(raw_tokens)):
                child_argv.append(raw_tokens[k])
            # Auto-registered 'help' subcommand: display sibling help.
            if self.subcommands[sub_idx]._is_help_subcommand:
                if len(child_argv) > 1:
                    var target_idx = self._find_subcommand(child_argv[1])
                    if (
                        target_idx >= 0
                        and not self.subcommands[target_idx]._is_help_subcommand
                    ):
                        var target = self._subcommand_for_dispatch(
                            target_idx, self.subcommands[target_idx].name
                        )
                        print(target._generate_help())
                        exit(0)
                # No target, unknown, or self-referential → root help.
                print(self._generate_help())
                exit(0)
            var child_copy = self._subcommand_for_dispatch(sub_idx, canon)
            var child_result = child_copy.parse_arguments(child_argv)
            # Bubble up persistent values from child to root result so
            # that root_result.get_flag("x") always works regardless of
            # whether the flag appeared before or after the subcommand
            # token. (If root already parsed the flag before reaching
            # the subcommand token, its value takes precedence.)
            # Also push down root-parsed persistent values to child
            # result so that sub_result.get_flag("x") always works too.
            for _pi in range(len(self.arguments)):
                if not self.arguments[_pi]._is_persistent:
                    continue
                var _pn = self.arguments[_pi].name
                # A value the user gave before the subcommand token must win
                # over the default the child filled in for the same argument.
                var root_given = result.was_provided(
                    _pn
                ) and not child_result.was_provided(_pn)
                # Bubble up: child parsed flag after subcommand token.
                if _pn in child_result._flags and _pn not in result._flags:
                    result._flags[_pn] = child_result._flags[_pn]
                if _pn in child_result._values and _pn not in result._values:
                    result._values[_pn] = child_result._values[_pn]
                if _pn in child_result._counts and _pn not in result._counts:
                    result._counts[_pn] = child_result._counts[_pn]
                # Push down: root parsed flag before subcommand token.
                if _pn in result._flags and (
                    root_given or _pn not in child_result._flags
                ):
                    child_result._flags[_pn] = result._flags[_pn]
                if _pn in result._values and (
                    root_given or _pn not in child_result._values
                ):
                    child_result._values[_pn] = result._values[_pn]
                if _pn in result._counts and (
                    root_given or _pn not in child_result._counts
                ):
                    child_result._counts[_pn] = result._counts[_pn]
                # Keep provenance in sync in both directions, so that group
                # constraints on either side see the same picture.
                if child_result.was_provided(_pn):
                    result._mark_provided(_pn)
                if result.was_provided(_pn):
                    child_result._mark_provided(_pn)
            result.subcommand = canon
            result._subcommand_results.append(child_result^)
            # All remaining tokens were consumed by the child.
            return len(raw_tokens)
        else:
            # No matching subcommand found.  When positionals are
            # not allowed (the usual case), produce a helpful error.
            # When allow_positional_with_subcommands is set, fall
            # through to positional handling below.
            if not self._allow_positional_with_subcommands:
                # Try typo suggestion for subcommand names.
                var sub_names = List[String]()
                for _si2 in range(len(self.subcommands)):
                    if (
                        not self.subcommands[_si2]._is_help_subcommand
                        and not self.subcommands[_si2]._is_hidden
                    ):
                        sub_names.append(self.subcommands[_si2].name)
                        for _ai2 in range(
                            len(self.subcommands[_si2]._command_aliases)
                        ):
                            sub_names.append(
                                self.subcommands[_si2]._command_aliases[_ai2]
                            )
                var suggestion = _suggest_similar(token, sub_names)

                # Multi-line error (pixi style):
                #   error: unrecognized subcommand 'foo'
                #
                #     tip: a similar subcommand exists: 'bar'
                #
                #   usage: prog <COMMAND> [OPTIONS]
                var err_msg = String("unrecognized subcommand '", token, "'")
                if Self._no_color_env():
                    print(
                        "error: " + err_msg,
                        file=stderr,
                    )
                    if suggestion:
                        print(file=stderr)
                        print(
                            "  tip: a similar subcommand exists: '"
                            + suggestion
                            + "'",
                            file=stderr,
                        )
                else:
                    # error: unrecognized subcommand 'foo'
                    # "error:" in red, message in plain, bad token in red.
                    print(
                        self._error_color
                        + "error:"
                        + _RESET
                        + " unrecognized subcommand '"
                        + self._error_color
                        + token
                        + _RESET
                        + "'",
                        file=stderr,
                    )
                    if suggestion:
                        print(file=stderr)
                        #   tip: a similar subcommand exists: 'build'
                        # "tip:" underlined, suggestion underlined.
                        print(
                            "  "
                            + _BOLD_YELLOW
                            + _UNDERLINE
                            + "tip:"
                            + _RESET
                            + " a similar subcommand exists: '"
                            + _BOLD_YELLOW
                            + _UNDERLINE
                            + suggestion
                            + _RESET
                            + "'",
                            file=stderr,
                        )
                print(file=stderr)
                print(self._colored_usage(), file=stderr)
                raise Error(err_msg)
            return -1

    # ===------------------------------------------------------------------=== #
    # Confirmation prompt
    # ===------------------------------------------------------------------=== #

    def _confirm(self, result: ParseResult) raises:
        """Prompts the user for confirmation if ``confirmation_option()`` is
        enabled and ``--yes`` / ``-y`` was not passed.

        Aborts with an error if the user does not confirm, or if stdin is
        not interactive (e.g. piped / ``/dev/null``).

        Args:
            result: The parse result (read-only; only checks the ``yes``
                flag).

        Raises:
            Error: If the user declines or stdin is unavailable.
        """
        if not self._confirmation_enabled:
            return
        if result.get_flag("yes"):
            return
        var prompt = self._confirmation_prompt + " [y/N]: "
        var value: String
        if not _stdin_is_open():
            self._error("Aborted (no interactive input available)")
        try:
            value = input(prompt)
        except:
            self._error("Aborted (no interactive input available)")
            return  # unreachable — _error() always raises; keeps the compiler happy
        var lower = value.lower()
        if lower != "y" and lower != "yes":
            self._error("Aborted")

    # ===------------------------------------------------------------------=== #
    # Interactive prompting
    # ===------------------------------------------------------------------=== #

    def _prompt_missing_arguments(self, mut result: ParseResult) raises:
        """Prompts the user interactively for arguments marked with ``.prompt()``
        that were not provided on the command line.

        Called after the parsing loop but before ``_apply_defaults()``, so
        that user-provided prompt responses take priority and defaults
        fill in only remaining gaps.  For flag arguments, the prompt
        accepts ``y``/``n`` (case-insensitive).  For arguments with
        choices, valid options are shown.  For arguments with a default,
        the default is displayed in parentheses and used when the user
        enters nothing.

        Prompting is skipped entirely when no arguments have
        ``.prompt()`` enabled.  When stdin is not a terminal (e.g.,
        piped input, CI environments, ``/dev/null``), or when ``input()``
        otherwise raises, the exception is caught, prompting stops
        gracefully, and any values collected so far are preserved.

        Args:
            result: The parse result to mutate in-place.

        Raises:
            Error: If validation or conversion of a prompted value fails.
        """
        # Fast path: skip entirely if no arguments have prompting enabled.
        var has_prompt_arguments = False
        for j in range(len(self.arguments)):
            if self.arguments[j]._prompt:
                has_prompt_arguments = True
                break
        if not has_prompt_arguments:
            return
        # A closed stdin is treated like end of input (see `_stdin_is_open`).
        if not _stdin_is_open():
            return

        for j in range(len(self.arguments)):
            ref a = self.arguments[j]
            if not a._prompt:
                continue
            if result.has(a.name):
                continue

            # ── Build prompt message ─────────────────────────────────
            var msg: String
            if a._prompt_text:
                msg = a._prompt_text
            elif a.help_text:
                msg = a.help_text
            else:
                msg = a.name

            # Show choices if defined.
            if len(a._choice_values) > 0:
                msg += " ["
                for c in range(len(a._choice_values)):
                    if c > 0:
                        msg += "/"
                    msg += a._choice_values[c]
                msg += "]"

            # Show default if available.
            if a._has_default:
                msg += String(" (", a._default_value, ")")

            # Flags get a y/n hint.
            if a._is_flag:
                msg += " [y/n]"

            msg += ": "

            # ── Read input ───────────────────────────────────────────
            var value: String
            if a._hide_input:
                # Hidden input, optionally echoing '*' per keystroke.
                try:
                    value = _read_password(msg, a._show_asterisk)
                except e:
                    # Ctrl-C means the user wants out: stop the whole parse.
                    # EOF or a read error just ends prompting, as below.
                    if String(e) == "password input cancelled":
                        self._error("Aborted (password input cancelled)")
                    return
            else:
                try:
                    value = input(msg)
                except e:
                    # EOF or stdin error — stop prompting entirely.
                    # This handles non-interactive / piped usage gracefully.
                    return

            if value.byte_length() == 0:
                # Empty input — fall through to _apply_defaults.
                continue
            # An answer typed at a prompt is user input, just like a token on
            # the command line.
            result._mark_provided(a.name)
            if a._is_flag:
                var lower = value.lower()
                if (
                    lower == "y"
                    or lower == "yes"
                    or lower == "true"
                    or lower == "1"
                ):
                    result._flags[a.name] = True
                elif (
                    lower == "n"
                    or lower == "no"
                    or lower == "false"
                    or lower == "0"
                ):
                    result._flags[a.name] = False
                else:
                    self._warn(
                        String(
                            "Invalid input for flag '",
                            a.name,
                            "': expected y/n, got '",
                            value,
                            "'",
                        )
                    )
            elif a._is_count:
                try:
                    result._counts[a.name] = Int(atol(value))
                except:
                    self._warn(
                        String(
                            "Invalid count for '", a.name, "': '", value, "'"
                        )
                    )
            elif a._is_positional:
                # Fill the correct positional slot.
                for k in range(len(result._positional_names)):
                    if result._positional_names[k] == a.name:
                        while len(result._positionals) <= k:
                            result._positionals.append("")
                        result._positionals[k] = value
                        break
            elif a._is_map:
                self._store_map_value(a, value, result)
            elif a._is_append or a._number_of_values > 1:
                self._store_append_value(a, value, result)
            else:
                # Validate choices before storing.
                if len(a._choice_values) > 0:
                    self._validate_choices(a, value)
                result._values[a.name] = value

    # ===------------------------------------------------------------------=== #
    # Defaults & validation helpers (extracted for subcommand reuse)
    # ===------------------------------------------------------------------=== #

    def _apply_defaults(self, mut result: ParseResult) raises:
        """Fills in default values for arguments not provided by the user.

        The default is written into the same storage that the argument's own
        accessor reads from — ``_flags`` for a flag, ``_counts`` for a
        counter, ``_lists`` / ``_maps`` for a collecting option, the matching
        slot for a positional, and ``_values`` for a plain option.  Storing
        every default in ``_values`` would leave ``get_flag()`` and
        ``get_list()`` blind to it.  ``add_argument()`` has already checked
        that the default text makes sense for the argument kind.

        Args:
            result: The parse result to mutate in-place.

        Raises:
            Error if a default value cannot be stored (e.g. a malformed
            ``key=value`` default on a map argument).

        Notes:

        This method is made standalone so that subcommands can reuse it.
        """
        for j in range(len(self.arguments)):
            ref a = self.arguments[j]
            if a._has_default and not result.has(a.name):
                if a._is_positional:
                    # Fill positional to the right slot.
                    for k in range(len(result._positional_names)):
                        if result._positional_names[k] == a.name:
                            while len(result._positionals) <= k:
                                result._positionals.append("")
                            if not result._positionals[k]:
                                result._positionals[k] = a._default_value
                elif a._is_count:
                    result._counts[a.name] = Int(atol(a._default_value))
                elif a._is_flag:
                    result._flags[a.name] = _parse_bool_literal(
                        a._default_value
                    )
                elif a._is_map:
                    self._store_map_value(a, a._default_value, result)
                elif a._is_append or a._number_of_values > 0:
                    self._store_append_value(a, a._default_value, result)
                else:
                    result._values[a.name] = a._default_value

        # Populate remainder-positional lists from collected positionals.
        # A remainder arg at positional slot N collects positionals[N:].
        var pos_slot: Int = 0
        for j in range(len(self.arguments)):
            if self.arguments[j]._is_positional:
                if self.arguments[j]._is_remainder:
                    # Always set the remainder list so callers can reliably
                    # get an empty list when no remainder tokens were present.
                    var lst = List[String]()
                    for k in range(pos_slot, len(result._positionals)):
                        lst.append(result._positionals[k])
                    result._lists[self.arguments[j].name] = lst^
                    break
                pos_slot += 1

    def _apply_implications(self, mut result: ParseResult):
        """Propagates implication rules on the parse result.

        For each registered ``implies(trigger, implied)`` triple, if
        ``trigger`` is present in ``result``, ``implied`` is automatically
        set.  Uses a fixed-point loop to support chained implications
        (A → B → C).

        The implied-argument kind (``"flag"`` or ``"count"``) is stored at
        registration time, so no argument scan is needed here.

        Args:
            result: The parse result to mutate in-place.
        """
        if len(self._implications) == 0:
            return

        # Fixed-point iteration: keep looping until no new values are set.
        var changed = True
        while changed:
            changed = False
            for i in range(len(self._implications)):
                var trigger = self._implications[i][0]
                var implied = self._implications[i][1]
                var kind = self._implications[i][2]  # "flag" or "count"
                # `was_provided`, not `has`: a value that only came from
                # `.default()` is not the user asking for the trigger, and
                # firing on it would mark the implied argument as supplied
                # and break every group constraint that reads it.  A flag the
                # user switched off (`--no-x`, `--x=false`) does not fire.
                var switched_off = not result._flags.get(trigger, True)
                if (
                    result.was_provided(trigger)
                    and not switched_off
                    and not result.has(implied)
                ):
                    if kind == "count":
                        result._counts[implied] = 1
                    else:
                        result._flags[implied] = True
                    # An implied argument counts as supplied: the user asked
                    # for it indirectly, by way of the trigger.
                    result._mark_provided(implied)
                    changed = True

    def _validate(self, mut result: ParseResult) raises:
        """Runs all post-parse validation checks on the result.

        Checks (in order):
        1. Required arguments are present.
        2. Positional argument count is not exceeded, and positional
           choices and deprecation warnings are applied.
        3. Mutually exclusive groups have at most one member set.
        4. Required-together groups are all-or-nothing.
        5. One-required groups have at least one member set.
        6. Conditional requirements are satisfied.
        7. Count ceilings are enforced (clamp + warn).
        8. Numeric range constraints are met (error or clamp + warn).

        Args:
            result: The parse result to validate (may be mutated by clamping).

        Raises:
            Error if any validation check fails.
        """
        # Validate required arguments.  A declared default still satisfies
        # the requirement (as in clap); what no longer satisfies it is an
        # empty positional slot padded by `_apply_defaults` on behalf of a
        # later positional that does have one.
        for j in range(len(self.arguments)):
            ref a = self.arguments[j]
            if (
                a._is_required
                and not a._has_default
                and not result.was_provided(a.name)
            ):
                self._error_with_usage(
                    String("Required argument '", a.name, "' was not provided")
                )

        # Validate positional argument count — too many arguments is an error.
        # Skip this check when a remainder positional is registered (it
        # deliberately collects an unbounded number of tokens).
        var has_remainder = False
        for _ri in range(len(self.arguments)):
            if self.arguments[_ri]._is_remainder:
                has_remainder = True
                break
        var expected_count: Int = len(result._positional_names)
        if (
            expected_count > 0
            and len(result._positionals) > expected_count
            and not has_remainder
        ):
            self._error_with_usage(
                String(
                    "Too many positional arguments: expected ",
                    String(expected_count),
                    ", got ",
                    String(len(result._positionals)),
                )
            )

        # Positionals are only collected while parsing, so their choices and
        # deprecation are checked here; options check both as they are read.
        # A value that comes from a default is not checked.
        for pi in range(len(result._positional_names)):
            if pi >= len(result._positionals):
                break
            var pname = result._positional_names[pi]
            if not result.was_provided(pname):
                continue
            for j in range(len(self.arguments)):
                ref a = self.arguments[j]
                if a.name != pname or not a._is_positional:
                    continue
                if not a._is_remainder:
                    self._validate_choices(a, result._positionals[pi])
                if a._deprecated_msg:
                    self._warn(
                        String(
                            "'", pname, "' is deprecated: ", a._deprecated_msg
                        )
                    )
                break

        # Validate mutually exclusive groups.
        for g in range(len(self._exclusive_groups)):
            var found = List[String]()
            for n in range(len(self._exclusive_groups[g])):
                var argument_name = self._exclusive_groups[g][n]
                if result.was_provided(argument_name):
                    found.append(argument_name)
            if len(found) > 1:
                var names_str = String("")
                for f in range(len(found)):
                    if f > 0:
                        names_str += ", "
                    names_str += self._display_name(found[f])
                self._error("Arguments are mutually exclusive: " + names_str)

        # Validate required-together groups.
        for g in range(len(self._required_groups)):
            var provided = List[String]()
            var missing = List[String]()
            for n in range(len(self._required_groups[g])):
                var argument_name = self._required_groups[g][n]
                if result.was_provided(argument_name):
                    provided.append(argument_name)
                else:
                    missing.append(argument_name)
            if len(provided) > 0 and len(missing) > 0:
                var missing_str = String("")
                for m in range(len(missing)):
                    if m > 0:
                        missing_str += ", "
                    missing_str += self._display_name(missing[m])
                var provided_str = String("")
                for p in range(len(provided)):
                    if p > 0:
                        provided_str += ", "
                    provided_str += self._display_name(provided[p])
                self._error(
                    String(
                        "Arguments required together: ",
                        missing_str,
                        " required when ",
                        provided_str,
                        " is provided",
                    )
                )

        # Validate one-required groups.
        for g in range(len(self._one_required_groups)):
            var found_any = False
            for n in range(len(self._one_required_groups[g])):
                var argument_name = self._one_required_groups[g][n]
                if result.was_provided(argument_name):
                    found_any = True
                    break
            if not found_any:
                var names_str = String("")
                for n in range(len(self._one_required_groups[g])):
                    if n > 0:
                        names_str += ", "
                    names_str += self._display_name(
                        self._one_required_groups[g][n]
                    )
                self._error(
                    "At least one of the following arguments is required: "
                    + names_str
                )

        # Validate conditional requirements.
        for g in range(len(self._conditional_reqs)):
            var target = self._conditional_reqs[g][0]
            var condition = self._conditional_reqs[g][1]
            if result.was_provided(condition) and not result.was_provided(
                target
            ):
                self._error(
                    String(
                        "Argument ",
                        self._display_name(target),
                        " is required when ",
                        self._display_name(condition),
                        " is provided",
                    )
                )

        # Validate count ceilings — clamp and warn.
        for j in range(len(self.arguments)):
            ref a = self.arguments[j]
            if a._is_count and a._has_count_max:
                var cur: Int
                try:
                    cur = result._counts[a.name]
                except:
                    continue
                if cur > a._count_max:
                    self._warn(
                        String(
                            self._display_name(a.name),
                            " count ",
                            String(cur),
                            " exceeds maximum ",
                            String(a._count_max),
                            ", capped to ",
                            String(a._count_max),
                        )
                    )
                    result._counts[a.name] = a._count_max

        # Validate numeric range constraints.
        for j in range(len(self.arguments)):
            ref a = self.arguments[j]
            if a._has_range and result.has(a.name):
                var display = self._display_name(a.name)
                # Get the raw string value(s) for this argument.
                if a._is_append:
                    var lst = result.get_list(a.name)
                    for k in range(len(lst)):
                        var v: Int = (
                            0  # _error() raises in except, so 0 is never used
                        )
                        try:
                            v = atol(lst[k])
                        except:
                            self._error(
                                String(
                                    "Expected an integer for ",
                                    self._display_name(a.name),
                                    ", got '",
                                    lst[k],
                                    "'",
                                )
                            )
                        if v < a._range_min or v > a._range_max:
                            if a._is_clamp:
                                var clamped = v
                                if v < a._range_min:
                                    clamped = a._range_min
                                elif v > a._range_max:
                                    clamped = a._range_max
                                self._warn(
                                    String(
                                        display,
                                        " value ",
                                        String(v),
                                        " is out of range [",
                                        String(a._range_min),
                                        ", ",
                                        String(a._range_max),
                                        "], clamped to ",
                                        String(clamped),
                                    )
                                )
                                result._lists[a.name][k] = String(clamped)
                            else:
                                self._error(
                                    String(
                                        "Value ",
                                        String(v),
                                        " for ",
                                        display,
                                        " is out of range [",
                                        String(a._range_min),
                                        ", ",
                                        String(a._range_max),
                                        "]",
                                    )
                                )
                else:
                    var raw: String
                    try:
                        raw = result.get_string(a.name)
                    except:
                        continue
                    var v: Int = (
                        0  # _error() raises in except, so 0 is never used
                    )
                    try:
                        v = atol(raw)
                    except:
                        self._error(
                            String(
                                "Expected an integer for ",
                                self._display_name(a.name),
                                ", got '",
                                raw,
                                "'",
                            )
                        )
                    if v < a._range_min or v > a._range_max:
                        if a._is_clamp:
                            var clamped = v
                            if v < a._range_min:
                                clamped = a._range_min
                            elif v > a._range_max:
                                clamped = a._range_max
                            self._warn(
                                String(
                                    display,
                                    " value ",
                                    String(v),
                                    " is out of range [",
                                    String(a._range_min),
                                    ", ",
                                    String(a._range_max),
                                    "], clamped to ",
                                    String(clamped),
                                )
                            )
                            result._values[a.name] = String(clamped)
                            if a._is_positional:
                                for pi in range(len(result._positional_names)):
                                    if result._positional_names[pi] == a.name:
                                        result._positionals[pi] = String(
                                            clamped
                                        )
                                        break
                        else:
                            self._error(
                                String(
                                    "Value ",
                                    String(v),
                                    " for ",
                                    display,
                                    " is out of range [",
                                    String(a._range_min),
                                    ", ",
                                    String(a._range_max),
                                    "]",
                                )
                            )

    # ===------------------------------------------------------------------=== #
    # Argument lookup helpers
    # ===------------------------------------------------------------------=== #

    def _is_known_option(self, token: String) -> Bool:
        """Check if a dash-prefixed token matches a defined option.

        Used by the ``allow_hyphen_values`` logic to decide whether a
        token should be dispatched to option parsing or consumed as a
        positional value.

        Args:
            token: The raw CLI token (e.g. ``--verbose``, ``-v``).

        Returns:
            True if the token matches a known long/short option.
        """
        if token.startswith("--"):
            var key = String(token[byte=2:])
            var has_eq = False
            if case .some(eq) = key.find("="):
                has_eq = True
                var key_part = String(key[byte=:eq])
                key = key_part^
            # An empty name is never a known option — see the matching guard
            # in `_parse_long_option`.
            if key.byte_length() == 0:
                return False
            # Recognise the `--no-<flag>` negation form for negatable long
            # options. Without this, `allow_hyphen_values` could swallow
            # `--no-foo` as a positional even though `foo` is a known
            # negatable flag. We mirror `_parse_long_option`'s resolution
            # rules here, which accept both an exact match and an
            # unambiguous prefix (e.g. `--no-col` -> `--no-color`).
            #
            # Negation is only valid without `=`: `_parse_long_option`
            # treats `--no-color=value` as a regular long option named
            # `no-color`, not as the negation of `color`. Skip the
            # negation special-case when the token uses `=` syntax so
            # that `--no-flag=value` is classified as known iff there is
            # an actual registered long name `no-flag`.
            if not has_eq and key.startswith("no-") and key.byte_length() > 3:
                var neg_key = String(key[byte=3:])
                for idx in range(len(self.arguments)):
                    if self.arguments[idx]._is_negatable and (
                        self.arguments[idx]._long_name == neg_key
                        or self.arguments[idx]._long_name.startswith(neg_key)
                    ):
                        return True
            for idx in range(len(self.arguments)):
                if self.arguments[idx]._long_name == key:
                    return True
                if self.arguments[idx]._long_name and self.arguments[
                    idx
                ]._long_name.startswith(key):
                    return True
                for j in range(len(self.arguments[idx]._alias_names)):
                    if self.arguments[idx]._alias_names[
                        j
                    ] == key or self.arguments[idx]._alias_names[j].startswith(
                        key
                    ):
                        return True
            return False
        elif token.startswith("-") and token.byte_length() > 1:
            var ch = String(token[byte = 1 : 1 + _char_byte_len(token, 1)])
            for idx in range(len(self.arguments)):
                if self.arguments[idx]._short_name == ch:
                    return True
            return False
        return False

    def _find_index_by_long(self, name: String) raises -> Int:
        """Finds an argument definition by its long name, alias, or unambiguous prefix.

        Resolution order:
        1. Exact match on long_name.
        2. Exact match on any alias.
        3. Prefix match on long_name.
        4. Prefix match on aliases.

        Returns an index rather than the ``Argument`` itself.  This runs once
        per option token, and handing back a copy meant deep-copying every
        field of the definition — a dozen heap allocations — only to read two
        or three of them.  Callers bind the result with ``ref``.

        Args:
            name: The long option name (without '--'), or an unambiguous prefix.

        Returns:
            The index into ``self.arguments`` of the matching argument.

        Raises:
            Error if no argument matches or the prefix is ambiguous.
        """
        # 1. Exact match on long_name.
        for i in range(len(self.arguments)):
            if self.arguments[i]._long_name == name:
                return i

        # 2. Exact match on aliases.
        for i in range(len(self.arguments)):
            for j in range(len(self.arguments[i]._alias_names)):
                if self.arguments[i]._alias_names[j] == name:
                    return i

        # 3. Prefix match on long_name.
        var candidates = List[String]()
        var candidate_idx: Int = -1
        for i in range(len(self.arguments)):
            if self.arguments[i]._long_name and self.arguments[
                i
            ]._long_name.startswith(name):
                candidates.append(self.arguments[i]._long_name)
                candidate_idx = i

        # 4. Prefix match on aliases.
        for i in range(len(self.arguments)):
            for j in range(len(self.arguments[i]._alias_names)):
                if self.arguments[i]._alias_names[j].startswith(name):
                    # Avoid duplicate if the same argument already matched via long_name.
                    var already = False
                    for k in range(len(candidates)):
                        if candidates[k] == self.arguments[i]._long_name:
                            already = True
                            break
                    if not already:
                        candidates.append(self.arguments[i]._long_name)
                        candidate_idx = i

        if len(candidates) == 1:
            return candidate_idx

        if len(candidates) > 1:
            var opts = String("")
            for j in range(len(candidates)):
                if j > 0:
                    opts += ", "
                opts += String("'--", candidates[j], "'")
            self._error(
                String("Ambiguous option '--", name, "' could match: ", opts)
            )

        # Collect all known long names + aliases for typo suggestion.
        var all_longs = List[String]()
        for i in range(len(self.arguments)):
            if self.arguments[i]._long_name != "":
                all_longs.append(self.arguments[i]._long_name)
            for j in range(len(self.arguments[i]._alias_names)):
                all_longs.append(self.arguments[i]._alias_names[j])

        # CJK punctuation error recovery: try substituting common CJK
        # punctuation (e.g. em-dash → hyphen) before Levenshtein.
        var cjk_suggestion = String("")
        if not self._disable_punctuation_correction:
            var corrected = _correct_cjk_punctuation(name)
            if corrected != name:
                # Check if the corrected name matches a known option.
                for i in range(len(self.arguments)):
                    if self.arguments[i]._long_name == corrected:
                        cjk_suggestion = corrected
                        break
                    for j in range(len(self.arguments[i]._alias_names)):
                        if self.arguments[i]._alias_names[j] == corrected:
                            cjk_suggestion = corrected
                            break

        var suggestion = _suggest_similar(
            name, all_longs
        ) if not cjk_suggestion else cjk_suggestion

        var err_msg = String("Unknown option '--", name, "'")
        if suggestion:
            var tip_detail = String(
                "a similar option exists: '--",
                suggestion,
                "'",
                (" (detected CJK punctuation)" if cjk_suggestion else ""),
            )
            if Self._no_color_env():
                print(
                    "error: " + self.name + ": " + err_msg,
                    file=stderr,
                )
                print(file=stderr)
                print("  tip: " + tip_detail, file=stderr)
            else:
                print(
                    self._error_color
                    + "error: "
                    + self.name
                    + ": "
                    + err_msg
                    + _RESET,
                    file=stderr,
                )
                print(file=stderr)
                print(
                    "  "
                    + _BOLD_YELLOW
                    + _UNDERLINE
                    + "tip:"
                    + _RESET
                    + " "
                    + tip_detail,
                    file=stderr,
                )
            raise Error(err_msg)
        self._error(err_msg)
        raise Error(
            "unreachable"
        )  # _error() always raises; satisfies Mojo's return checker

    def _find_index_by_short(self, name: String) raises -> Int:
        """Finds an argument definition by its short name.

        Returns an index rather than the ``Argument`` itself, for the same
        reason as ``_find_index_by_long``.

        Args:
            name: The short option name (without '-').

        Returns:
            The index into ``self.arguments`` of the matching argument.

        Raises:
            Error if no argument matches.
        """
        for i in range(len(self.arguments)):
            if self.arguments[i]._short_name == name:
                return i
        # Short options are always a single character; any two single-character
        # inputs have Levenshtein distance ≤ 1, so the threshold would always
        # fire and produce meaningless suggestions (e.g. "-z" → "Did you mean
        # '-v'?"). Suggestions are therefore disabled for short options.
        self._error(String("Unknown option '-", name, "'"))
        raise Error(
            "unreachable"
        )  # _error() always raises; satisfies Mojo's return checker

    def _find_subcommand(self, name: String) -> Int:
        """Returns the index of the registered subcommand matching `name`.

        Checks primary names first, then aliases.

        Args:
            name: Subcommand name or alias to look up.

        Returns:
            The index into `self.subcommands`, or `-1` if not found.
        """
        # 1. Exact match on primary name.
        for i in range(len(self.subcommands)):
            if self.subcommands[i].name == name:
                return i
        # 2. Match on aliases.
        for i in range(len(self.subcommands)):
            for j in range(len(self.subcommands[i]._command_aliases)):
                if self.subcommands[i]._command_aliases[j] == name:
                    return i
        return -1

    def _display_name(self, name: String) -> String:
        """Returns a user-facing display string for an argument.

        Checks long name first, then short name, then falls back to
        the internal name wrapped in quotes.

        Args:
            name: The internal argument name.

        Returns:
            A string such as `'--output'`, `'-o'`, or `'name'`.
        """
        for i in range(len(self.arguments)):
            if self.arguments[i].name == name:
                if self.arguments[i]._long_name:
                    return "'--" + self.arguments[i]._long_name + "'"
                elif self.arguments[i]._short_name:
                    return "'-" + self.arguments[i]._short_name + "'"
                break
        return "'" + name + "'"

    def _validate_choices(self, argument: Argument, value: String) raises:
        """Validates that the value is in the allowed choices.

        Args:
            argument: The argument definition.
            value: The value to validate.

        Raises:
            Error if the value is not in the allowed choices.
        """
        if len(argument._choice_values) == 0:
            return
        for i in range(len(argument._choice_values)):
            if argument._choice_values[i] == value:
                return
        var allowed = String("")
        for i in range(len(argument._choice_values)):
            if i > 0:
                allowed += ", "
            allowed += String("'", argument._choice_values[i], "'")
        self._error(
            String(
                "Invalid value '",
                value,
                "' for argument '",
                argument.name,
                "' (choose from ",
                allowed,
                ")",
            )
        )

    def _store_scalar_value(
        self, argument: Argument, value: String, mut result: ParseResult
    ) raises:
        """Stores a single value for a scalar/append/map argument.

        Centralises the three-way dispatch repeated by every option
        parser (long, short-single, short-merged):

        - map arguments parse `key=value` via `_store_map_value`;
        - append arguments accumulate via `_store_append_value`
          (with delimiter splitting handled there);
        - scalar arguments validate choices and overwrite `_values`.
        """
        result._mark_provided(argument.name)
        if argument._is_map:
            self._store_map_value(argument, value, result)
        elif argument._is_append:
            self._store_append_value(argument, value, result)
        else:
            self._validate_choices(argument, value)
            result._values[argument.name] = value

    @staticmethod
    def _increment_count(name: String, mut result: ParseResult):
        """Increments the count for a count-flag argument (`-vvv` style)."""
        var cur: Int = 0
        try:
            cur = result._counts[name]
        except:
            pass
        result._counts[name] = cur + 1
        result._mark_provided(name)

    def _consume_nargs(
        self,
        argument: Argument,
        raw_tokens: List[String],
        start: Int,
        display: String,
        mut result: ParseResult,
    ) raises -> Int:
        """Consumes exactly `argument._number_of_values` value tokens.

        Used by all three option parsers.  `display` is the user-facing
        option spelling (`--key` or `-k`) used in the error message;
        `start` is the index of the option token itself, and the
        returned index points at the last consumed value (the caller
        advances past it).
        """
        var i = start
        if argument.name not in result._lists:
            result._lists[argument.name] = List[String]()
        for _n in range(argument._number_of_values):
            i += 1
            if i >= len(raw_tokens):
                self._error(
                    String(
                        "Option '",
                        display,
                        "' requires ",
                        String(argument._number_of_values),
                        " values",
                    )
                )
            self._reject_option_as_value(argument, display, raw_tokens[i])
            self._validate_choices(argument, raw_tokens[i])
            result._lists[argument.name].append(raw_tokens[i])
        result._mark_provided(argument.name)
        return i

    def _reject_option_as_value(
        self, argument: Argument, display: String, token: String
    ) raises:
        """Errors out when *token* is an option rather than a value.

        Called before an option consumes the next token on the command line.
        Only *registered* options (and the `--` end-of-options marker) are
        refused, so a value that merely starts with a hyphen — a negative
        number, an unregistered `-foo` — still goes through.  Arguments
        declared with ``.allow_hyphen_values()`` opt out of the check
        entirely.

        Args:
            argument: The argument that is about to consume the token.
            display: The user-facing spelling of the option (`--key` / `-k`).
            token: The token that would be consumed as the value.

        Raises:
            Error if the token is a registered option or the `--` marker.
        """
        if argument._allow_hyphen_values:
            return
        if token == "--" or self._is_known_option(token):
            self._error(
                String(
                    "Option '",
                    display,
                    "' requires a value, but found the option '",
                    token,
                    "'",
                )
            )

    def _find_remainder_slot(self) -> Int:
        """Returns the positional-slot index of the remainder argument
        (the one declared with `.remainder()`), or `-1` if none.

        Extracted so that `parse_arguments` and `parse_known_arguments`
        share a single canonical implementation.
        """
        var remainder_pos_idx: Int = -1
        for _ri in range(len(self.arguments)):
            if self.arguments[_ri]._is_remainder:
                var slot: Int = 0
                for _rj in range(len(self.arguments)):
                    if self.arguments[_rj]._is_positional:
                        if self.arguments[_rj].name == self.arguments[_ri].name:
                            remainder_pos_idx = slot
                            break
                        slot += 1
                break
        return remainder_pos_idx

    def _store_append_value(
        self, argument: Argument, value: String, mut result: ParseResult
    ) raises:
        """Stores a value for an append-type argument, handling delimiter splitting.

        If the argument has a delimiter set, the value is split by that
        delimiter and each piece is validated and appended individually.
        Otherwise, the whole value is validated and appended as-is.

        Args:
            argument: The argument definition.
            value: The raw value string.
            result: The ParseResult to store into.
        """
        if argument.name not in result._lists:
            result._lists[argument.name] = List[String]()
        if argument._delimiter_char:
            var val = value
            if not self._disable_fullwidth_correction:
                val = _fullwidth_to_halfwidth(value)
            var parts = val.split(argument._delimiter_char)
            for p in range(len(parts)):
                var piece = String(parts[p])
                if piece:  # skip empty pieces from e.g. trailing comma
                    self._validate_choices(argument, piece)
                    result._lists[argument.name].append(piece)
        else:
            self._validate_choices(argument, value)
            result._lists[argument.name].append(value)

    def _store_map_value(
        self, argument: Argument, value: String, mut result: ParseResult
    ) raises:
        """Stores a key=value pair for a map-type argument.

        The value must contain '=' to separate key and value.
        If the argument has a delimiter set, the raw value is first
        split by that delimiter and each piece is parsed as key=value.

        Args:
            argument: The argument definition.
            value: The raw value string (e.g., "key=value").
            result: The ParseResult to store into.
        """
        if argument.name not in result._maps:
            result._maps[argument.name] = Dict[String, String]()
        # Also store in lists for has() detection.
        if argument.name not in result._lists:
            result._lists[argument.name] = List[String]()

        if argument._delimiter_char:
            var val = value
            if not self._disable_fullwidth_correction:
                val = _fullwidth_to_halfwidth(value)
            var parts = val.split(argument._delimiter_char)
            for p in range(len(parts)):
                var piece = String(parts[p])
                if piece:
                    var found = piece.find("=")
                    if not found:
                        self._error(
                            String(
                                "Invalid key=value format '",
                                piece,
                                "' for argument '",
                                argument.name,
                                "'",
                            )
                        )
                    var eq = found.value()
                    var k = String(piece[byte=:eq])
                    var v = String(piece[byte = eq + 1 :])
                    result._maps[argument.name][k] = v
                    result._lists[argument.name].append(piece)
        else:
            var found = value.find("=")
            if not found:
                self._error(
                    String(
                        "Invalid key=value format '",
                        value,
                        "' for argument '",
                        argument.name,
                        "'",
                    )
                )
            var eq = found.value()
            var k = String(value[byte=:eq])
            var v = String(value[byte = eq + 1 :])
            result._maps[argument.name][k] = v
            result._lists[argument.name].append(value)

    def _generate_help(self, color: Bool = True) -> String:
        """Generates a help message from registered arguments.

        Delegates to five sub-methods, one for each section of the help
        output: usage line, positional arguments, options (local and
        global), subcommands, and tips.

        Args:
            color: When True (default), include ANSI colour codes.

        Returns:
            A formatted help string.
        """
        # Resolve colour tokens — empty strings when colour is off.
        # NO_COLOR env var overrides the color parameter.
        var use_color = color and not Self._no_color_env()
        var header_color = (_BOLD_UL + self._header_color) if use_color else ""
        var program_color = self._program_color if use_color else ""
        var short_option_color = self._short_option_color if use_color else ""
        var long_option_color = self._long_option_color if use_color else ""
        var value_color = self._value_color if use_color else ""
        var positional_color = self._positional_color if use_color else ""
        var command_color = self._command_color if use_color else ""
        var reset_code = _RESET if use_color else ""

        # Dynamic line width (terminal columns − 2, capped at 120).
        var line_width = _help_line_width()

        var s = String("")
        s += self._help_usage_line(
            program_color,
            short_option_color,
            long_option_color,
            value_color,
            positional_color,
            header_color,
            reset_code,
            line_width,
        )
        s += self._help_positionals_section(
            positional_color,
            value_color,
            header_color,
            reset_code,
            line_width,
        )
        s += self._help_options_section(
            short_option_color,
            long_option_color,
            value_color,
            header_color,
            reset_code,
            line_width,
        )
        s += self._help_commands_section(
            command_color,
            header_color,
            reset_code,
            line_width,
        )
        s += self._help_tips_section(header_color, reset_code)
        return s

    def _help_usage_line(
        self,
        program_color: String,
        short_option_color: String,
        long_option_color: String,
        value_color: String,
        positional_color: String,
        header_color: String,
        reset_code: String,
        line_width: Int = 0,
    ) -> String:
        """Generates the description and usage line of help output.

        Args:
            program_color: ANSI colour code for the program name.
            short_option_color: ANSI colour code for short options in summary.
            long_option_color: ANSI colour code for long options in summary.
            value_color: ANSI colour code for value names in summary.
            positional_color: ANSI colour code for positional arg names in summary.
            header_color: ANSI colour code for section headers (empty if colour off).
            reset_code: ANSI reset code (empty if colour off).
            line_width: Total line width (0 = auto-detect via terminal).

        Returns:
            The description (if any) and usage line string.
        """
        var w_line = line_width if line_width > 0 else _help_line_width()
        var s = String("")
        if self.description:
            s += _wrap_text_at(self.description, w_line) + "\n\n"

        # Usage line.
        if self._custom_usage:
            s += String(header_color, "usage:", reset_code, " ")
            s += self._custom_usage + "\n\n"
            return s
        s += String(header_color, "usage:", reset_code, " ")
        s += program_color + self.name + reset_code

        # Collect usage tokens (plain and coloured) for wrapping.
        var usage_tokens_plain = List[String]()
        var usage_tokens_colored = List[String]()

        # Show positional arguments in usage line.
        for i in range(len(self.arguments)):
            if (
                self.arguments[i]._is_positional
                and not self.arguments[i]._is_hidden
            ):
                var display = self.arguments[i].name
                if self.arguments[i]._is_remainder:
                    display += "..."
                if self.arguments[i]._is_required:
                    usage_tokens_plain.append("<" + display + ">")
                    usage_tokens_colored.append(
                        positional_color + "<" + display + ">" + reset_code
                    )
                else:
                    usage_tokens_plain.append("[" + display + "]")
                    usage_tokens_colored.append(
                        positional_color + "[" + display + "]" + reset_code
                    )

        # Show <COMMAND> placeholder when subcommands are registered.
        var has_subcommands = False
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                has_subcommands = True
                break
        if has_subcommands:
            usage_tokens_plain.append("<COMMAND>")
            usage_tokens_colored.append(
                positional_color + "<COMMAND>" + reset_code
            )

        usage_tokens_plain.append("[OPTIONS]")
        usage_tokens_colored.append(
            long_option_color + "[OPTIONS]" + reset_code
        )

        # Build the usage line with wrapping at the detected line width.
        var prefix_plain = "usage: " + self.name
        var prefix_width = _display_width(prefix_plain)
        var indent = String("")
        for _ in range(prefix_width):
            indent += " "

        # Check if everything fits on one line.
        var total_plain = prefix_plain
        for ti in range(len(usage_tokens_plain)):
            total_plain += " " + usage_tokens_plain[ti]

        if _display_width(total_plain) <= w_line:
            # Single line — append coloured tokens directly.
            for ti in range(len(usage_tokens_colored)):
                s += " " + usage_tokens_colored[ti]
        else:
            # Multi-line: wrap tokens with " \" continuation.
            var cur_width = prefix_width  # current line width (plain)
            for ti in range(len(usage_tokens_plain)):
                var tw = _display_width(usage_tokens_plain[ti])
                # +1 for the preceding space, +2 for " \" if not last token.
                var is_last = ti == len(usage_tokens_plain) - 1
                var trail = 0 if is_last else 2  # reserve for " \"
                if (
                    cur_width + 1 + tw + trail > w_line
                    and cur_width > prefix_width
                ):
                    # Wrap: end current line, start new indented line.
                    s += " \\\n" + indent
                    cur_width = prefix_width
                s += " " + usage_tokens_colored[ti]
                cur_width += 1 + tw

        s += "\n\n"
        return s

    def _help_positionals_section(
        self,
        positional_color: String,
        value_color: String,
        header_color: String,
        reset_code: String,
        line_width: Int = 0,
    ) -> String:
        """Generates the 'arguments:' section listing positional arguments.

        Uses a two-pass approach: first collects plain and coloured text
        to compute dynamic column padding, then assembles the final lines.

        Args:
            positional_color: ANSI colour code for positional argument names.
            value_color: ANSI colour code for value names (unused here
                but kept for signature consistency).
            header_color: ANSI colour code for section headers.
            reset_code: ANSI reset code.
            line_width: Total line width (0 = auto-detect via terminal).

        Returns:
            The positional arguments section, or empty string if none.
        """
        var has_positional = False
        for i in range(len(self.arguments)):
            if (
                self.arguments[i]._is_positional
                and not self.arguments[i]._is_hidden
            ):
                has_positional = True
                break

        if not has_positional:
            return ""

        # Two-pass for dynamic padding.
        var pos_plains = List[String]()  # plain text for padding calc
        var pos_colors = List[String]()  # coloured text for display
        var pos_helps = List[String]()
        for i in range(len(self.arguments)):
            if (
                self.arguments[i]._is_positional
                and not self.arguments[i]._is_hidden
            ):
                var name_display = self.arguments[i].name
                if self.arguments[i]._is_remainder:
                    name_display += "..."
                var plain = String("  ") + name_display
                var colored = (
                    String("  ") + positional_color + name_display + reset_code
                )
                pos_plains.append(plain)
                pos_colors.append(colored)
                var help = self.arguments[i].help_text
                if self.arguments[i]._deprecated_msg:
                    if help:
                        help += " "
                    help += String(
                        "[deprecated: ", self.arguments[i]._deprecated_msg, "]"
                    )
                pos_helps.append(help)

        var s = String(header_color, "arguments:", reset_code, "\n")
        var pos_indices = List[Int]()
        for k in range(len(pos_plains)):
            pos_indices.append(k)
        var pos_layout = _section_desc_layout(
            pos_plains, pos_indices, line_width
        )
        var pos_ds = pos_layout[0]
        var pos_dw = pos_layout[1]
        for k in range(len(pos_plains)):
            s += (
                _format_two_column_line(
                    pos_colors[k],
                    pos_plains[k],
                    pos_helps[k],
                    pos_ds,
                    pos_dw,
                )
                + "\n"
            )
        s += "\n"
        return s

    def _help_options_section(
        self,
        short_option_color: String,
        long_option_color: String,
        value_color: String,
        header_color: String,
        reset_code: String,
        line_width: Int = 0,
    ) -> String:
        """Generates the 'options:', group, and 'global options:' sections.

        Separates local options from persistent (global) options and
        displays them under distinct headings.  Options with a `.group()`
        are shown under their group heading.  Built-in `--help` and
        `--version` are always appended to the ungrouped local section.

        Args:
            short_option_color: ANSI colour code for short option names.
            long_option_color: ANSI colour code for long option names.
            value_color: ANSI colour code for value names / metavar.
            header_color: ANSI colour code for section headers.
            reset_code: ANSI reset code.
            line_width: Total line width (0 = auto-detect via terminal).

        Returns:
            The options section string.
        """
        var opt_plains = List[String]()
        var opt_colors = List[String]()
        var opt_helps = List[String]()
        var opt_persistent = List[Bool]()
        var opt_groups = List[String]()

        for i in range(len(self.arguments)):
            ref a = self.arguments[i]
            if not a._is_positional and not a._is_hidden:
                var plain = String("  ")
                var colored = String("  ")
                if a._short_name:
                    plain += "-" + a._short_name
                    colored += String(
                        short_option_color,
                        "-",
                        a._short_name,
                        reset_code,
                    )
                    if a._long_name:
                        plain += ", "
                        colored += ", "
                else:
                    plain += "    "
                    colored += "    "
                if a._long_name:
                    var long_part = String("--") + a._long_name
                    plain += long_part
                    colored += long_option_color + long_part + reset_code
                    if a._is_negatable:
                        var neg_part = String(" / --no-") + a._long_name
                        plain += neg_part
                        colored += String(
                            " / ",
                            long_option_color,
                            "--no-",
                            a._long_name,
                            reset_code,
                        )
                    # Show aliases.
                    for j in range(len(a._alias_names)):
                        var alias_part = String(", --") + a._alias_names[j]
                        plain += alias_part
                        colored += String(
                            ", ",
                            long_option_color,
                            "--",
                            a._alias_names[j],
                            reset_code,
                        )

                # Show value_name or choices for value-taking options.
                if not a._is_flag and not a._is_count:
                    var ncount = a._number_of_values
                    var repeat = ncount if ncount > 0 else 1
                    var append_dots = a._is_append and ncount == 0
                    # Determine separator and wrapping for require_equals/default_if_no_value.
                    var sep = String("=") if self.arguments[
                        i
                    ]._require_equals else String(" ")
                    var open_bracket = String("[") if self.arguments[
                        i
                    ]._has_default_if_no_value else String("")
                    var close_bracket = String("]") if self.arguments[
                        i
                    ]._has_default_if_no_value else String("")
                    if a._value_name:
                        var raw_mv = a._value_name
                        var mv: String
                        if a._value_name_wrapped:
                            mv = String("<", raw_mv, ">")
                        else:
                            mv = raw_mv
                        var mv_plain = String("")
                        var mv_colored = String("")
                        for _r in range(repeat - 1):
                            mv_plain += " " + mv
                            mv_colored += String(
                                " ", value_color, mv, reset_code
                            )
                        # Last (or only) occurrence — attach "..." if append.
                        var last = mv + ("..." if append_dots else "")
                        mv_plain += open_bracket + sep + last + close_bracket
                        mv_colored += (
                            open_bracket
                            + sep
                            + value_color
                            + last
                            + reset_code
                            + close_bracket
                        )
                        plain += mv_plain
                        colored += mv_colored
                    elif len(a._choice_values) > 0:
                        var choices_str = String("{")
                        for j in range(len(a._choice_values)):
                            if j > 0:
                                choices_str += ","
                            choices_str += a._choice_values[j]
                        choices_str += "}"
                        var suffix = choices_str
                        if append_dots:
                            suffix += "..."
                        plain += open_bracket + sep + suffix + close_bracket
                        colored += (
                            open_bracket
                            + sep
                            + value_color
                            + suffix
                            + reset_code
                            + close_bracket
                        )
                    else:
                        # Default placeholder: <key=value> for map, <name> otherwise.
                        var tag: String
                        if a._is_map:
                            tag = "<key=value>"
                        else:
                            tag = String("<", a.name, ">")
                        var ph_plain = String("")
                        var ph_colored = String("")
                        for _r in range(repeat - 1):
                            ph_plain += " " + tag
                            ph_colored += String(
                                " ", value_color, tag, reset_code
                            )
                        # Last (or only) — attach "..." if append.
                        var last = tag + ("..." if append_dots else "")
                        ph_plain += open_bracket + sep + last + close_bracket
                        ph_colored += (
                            open_bracket
                            + sep
                            + value_color
                            + last
                            + reset_code
                            + close_bracket
                        )
                        plain += ph_plain
                        colored += ph_colored

                opt_plains.append(plain)
                opt_colors.append(colored)
                opt_persistent.append(a._is_persistent)
                opt_groups.append(a._group)
                # Append deprecation notice to help text if applicable.
                var help = a.help_text
                if a._deprecated_msg:
                    if help:
                        help += " "
                    help += String("[deprecated: ", a._deprecated_msg, "]")
                opt_helps.append(help)

        # Built-in options (always shown under local ungrouped "options:" section).
        var help_plain = String("  -h, --help")
        var help_colored = (
            "  "
            + short_option_color
            + "-h"
            + reset_code
            + ", "
            + long_option_color
            + "--help"
            + reset_code
        )  # Not show -? in help message as it requires quoting in some shells
        var version_plain = String("  -V, --version")
        var version_colored = String(
            "  ",
            short_option_color,
            "-V",
            reset_code,
            ", ",
            long_option_color,
            "--version",
            reset_code,
        )
        opt_plains.append(help_plain)
        opt_colors.append(help_colored)
        opt_persistent.append(False)
        opt_groups.append(String(""))
        opt_helps.append(String("Show this help message"))
        opt_plains.append(version_plain)
        opt_colors.append(version_colored)
        opt_persistent.append(False)
        opt_groups.append(String(""))
        opt_helps.append(String("Show version"))
        if self._completions_enabled and not self._completions_is_subcommand:
            var comp_plain = String(
                "      --" + self._completions_name + " <SHELL>"
            )
            var comp_colored = String(
                "      ",
                long_option_color,
                "--",
                self._completions_name,
                reset_code,
                " ",
                value_color,
                "<SHELL>",
                reset_code,
            )
            opt_plains.append(comp_plain)
            opt_colors.append(comp_colored)
            opt_persistent.append(False)
            opt_groups.append(String(""))
            opt_helps.append(
                String("Generate shell completion (bash, zsh, fish)")
            )

        # Check if there are any persistent (global) options.
        var has_global = False
        for k in range(len(opt_persistent)):
            if opt_persistent[k]:
                has_global = True
                break

        # Collect distinct group names in order of first appearance.
        var group_names = List[String]()
        for k in range(len(opt_groups)):
            if opt_groups[k] and not opt_persistent[k]:
                var found = False
                for g in range(len(group_names)):
                    if group_names[g] == opt_groups[k]:
                        found = True
                        break
                if not found:
                    group_names.append(opt_groups[k])

        # --- Per-section dynamic padding (capped at _HELP_OPT_WIDTH) ---

        # --- Ungrouped local options (options:) ---
        var ungrouped_idx = List[Int]()
        for k in range(len(opt_plains)):
            if not opt_persistent[k] and not opt_groups[k]:
                ungrouped_idx.append(k)
        var ug_layout = _section_desc_layout(
            opt_plains, ungrouped_idx, line_width
        )
        var ug_ds = ug_layout[0]
        var ug_dw = ug_layout[1]
        var s = String(header_color, "options:", reset_code, "\n")
        for ki in range(len(ungrouped_idx)):
            var k = ungrouped_idx[ki]
            s += (
                _format_two_column_line(
                    opt_colors[k],
                    opt_plains[k],
                    opt_helps[k],
                    ug_ds,
                    ug_dw,
                )
                + "\n"
            )

        # --- Grouped local options (one section per group) ---
        for g in range(len(group_names)):
            var gname = group_names[g]
            var grp_idx = List[Int]()
            for k in range(len(opt_plains)):
                if not opt_persistent[k] and opt_groups[k] == gname:
                    grp_idx.append(k)
            var g_layout = _section_desc_layout(opt_plains, grp_idx, line_width)
            var g_ds = g_layout[0]
            var g_dw = g_layout[1]
            s += String("\n", header_color, gname, ":", reset_code, "\n")
            for ki in range(len(grp_idx)):
                var k = grp_idx[ki]
                s += (
                    _format_two_column_line(
                        opt_colors[k],
                        opt_plains[k],
                        opt_helps[k],
                        g_ds,
                        g_dw,
                    )
                    + "\n"
                )

        # Global (persistent) options — shown under a separate heading.
        if has_global:
            var gl_idx = List[Int]()
            for k in range(len(opt_plains)):
                if opt_persistent[k]:
                    gl_idx.append(k)
            var gl_layout = _section_desc_layout(opt_plains, gl_idx, line_width)
            var gl_ds = gl_layout[0]
            var gl_dw = gl_layout[1]
            s += String("\n", header_color, "global options:", reset_code, "\n")
            for ki in range(len(gl_idx)):
                var k = gl_idx[ki]
                s += (
                    _format_two_column_line(
                        opt_colors[k],
                        opt_plains[k],
                        opt_helps[k],
                        gl_ds,
                        gl_dw,
                    )
                    + "\n"
                )

        return s

    def _help_commands_section(
        self,
        command_color: String,
        header_color: String,
        reset_code: String,
        line_width: Int = 0,
    ) -> String:
        """Generates the 'commands:' section listing registered subcommands.

        Args:
            command_color: ANSI colour code for subcommand names.
            header_color: ANSI colour code for section headers.
            reset_code: ANSI reset code.
            line_width: Total line width (0 = auto-detect via terminal).

        Returns:
            The commands section string, or empty string if no subcommands.
        """
        var has_subcommands = False
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                has_subcommands = True
                break
        # Also count completions subcommand if in subcommand mode.
        if self._completions_enabled and self._completions_is_subcommand:
            has_subcommands = True

        if not has_subcommands:
            return ""

        var cmd_plains = List[String]()
        var cmd_colors = List[String]()
        var cmd_helps = List[String]()
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                # Build label: "name" or "name, alias1, alias2".
                var label = self.subcommands[i].name
                for _ai in range(len(self.subcommands[i]._command_aliases)):
                    label += ", " + self.subcommands[i]._command_aliases[_ai]
                var plain = String("  ") + label
                var colored = String("  ") + command_color + label + reset_code
                cmd_plains.append(plain)
                cmd_colors.append(colored)
                cmd_helps.append(self.subcommands[i].description)
        # Append completions subcommand if in subcommand mode.
        if self._completions_enabled and self._completions_is_subcommand:
            var cname = self._completions_name
            var plain = String("  ") + cname
            var colored = String("  ") + command_color + cname + reset_code
            cmd_plains.append(plain)
            cmd_colors.append(colored)
            cmd_helps.append(
                String("Generate shell completion (bash, zsh, fish)")
            )
        var cmd_indices = List[Int]()
        for k in range(len(cmd_plains)):
            cmd_indices.append(k)
        var cmd_layout = _section_desc_layout(
            cmd_plains, cmd_indices, line_width
        )
        var cmd_ds = cmd_layout[0]
        var cmd_dw = cmd_layout[1]
        var s = String("\n", header_color, "commands:", reset_code, "\n")
        for k in range(len(cmd_plains)):
            s += (
                _format_two_column_line(
                    cmd_colors[k],
                    cmd_plains[k],
                    cmd_helps[k],
                    cmd_ds,
                    cmd_dw,
                )
                + "\n"
            )

        return s

    def _help_tips_section(
        self, header_color: String, reset_code: String
    ) -> String:
        """Generates the 'tips:' section with hints and user-defined tips.

        Automatically adds a `--` separator hint when positional
        arguments are registered.  User-defined tips (added via
        `add_tip()`) are always included.

        Args:
            header_color: ANSI colour code for section headers.
            reset_code: ANSI reset code (empty if colour off).

        Returns:
            The tips section string, or empty string if no tips.
        """
        var has_positional = False
        for i in range(len(self.arguments)):
            if (
                self.arguments[i]._is_positional
                and not self.arguments[i]._is_hidden
            ):
                has_positional = True
                break

        # Tip: show '--' separator hint when positional arguments are registered.
        # When negative numbers are already handled automatically (either via
        # explicit allow_negative_numbers(), allow_negative_expressions(),
        # or auto-detect: no digit short options), the example changes to
        # a generic dash-prefixed value rather than '-10.18'.
        var tip_lines = List[String]()
        if has_positional:
            if self._allow_negative_expressions:
                tip_lines.append(
                    "Use '--' to force option-like tokens into positionals:  "
                    + self.name
                    + " -- -p"
                )
            else:
                var neg_auto = self._allow_negative_numbers
                if not neg_auto:
                    var has_digit_short = False
                    for _ti in range(len(self.arguments)):
                        var sc = self.arguments[_ti]._short_name
                        if (
                            sc.byte_length() == 1
                            and sc[byte=0:1] >= "0"
                            and sc[byte=0:1] <= "9"
                        ):
                            has_digit_short = True
                            break
                    neg_auto = not has_digit_short
                if neg_auto:
                    tip_lines.append(
                        "Use '--' to pass values starting with '-' as"
                        " positionals:  "
                        + self.name
                        + " -- -my-value"
                    )
                else:
                    tip_lines.append(
                        "Use '--' to pass values that start with '-' (e.g.,"
                        " negative numbers):  "
                        + self.name
                        + " -- -10.18"
                    )

        # User-defined tips — always shown when present.
        for _ti in range(len(self._tips)):
            tip_lines.append(self._tips[_ti])

        if len(tip_lines) == 0:
            return ""

        var s = String("\n", header_color, "tips:", reset_code, "\n")
        for _ti in range(len(tip_lines)):
            s += String("  ", tip_lines[_ti], "\n")
        return s

    # ===------------------------------------------------------------------=== #
    # Shell completion generation
    # ===------------------------------------------------------------------=== #

    def generate_completion[shell: StringLiteral](self) -> String:
        """Generates a shell completion script (compile-time validated).

        The shell name is validated at compile time via `comptime assert`.
        Use this overload when the shell is known at development time.

        Parameters:
            shell: One of `"bash"`, `"zsh"`, or `"fish"`
                   (case-sensitive). Invalid names are caught at compile
                   time.

        Returns:
            The completion script as a string.

        Examples:

        ```mojo
        from argmojo import Command
        var app = Command("myapp", "My application")
        var script = app.generate_completion["bash"]()
        ```
        """
        comptime assert shell == "fish" or shell == "zsh" or shell == "bash", (
            "Unknown shell '" + shell + "'. Choose from: bash, zsh, fish"
        )

        comptime if shell == "fish":
            return self._completion_fish()
        elif shell == "zsh":
            return self._completion_zsh()
        else:  # shell == "bash"
            return self._completion_bash()

    def generate_completion(self, shell: String) raises -> String:
        """Generates a shell completion script (runtime dispatch).

        The shell name is validated at runtime.  Use this overload when
        the shell name comes from user input (e.g. `--completions`).

        Args:
            shell: One of `"bash"`, `"zsh"`, or `"fish"`
                   (case-insensitive).

        Returns:
            The completion script as a string.

        Raises:
            Error if *shell* is not recognised.
        """
        var lower = shell.lower()
        if lower == "fish":
            return self._completion_fish()
        if lower == "zsh":
            return self._completion_zsh()
        if lower == "bash":
            return self._completion_bash()
        raise Error(
            String("Unknown shell '", shell, "'. Choose from: bash, zsh, fish")
        )

    def _completion_fish(self) -> String:
        """Generates a Fish shell completion script.

        Each option/subcommand becomes a single `complete` line.
        Subcommand-specific completions use
        `-n '__fish_seen_subcommand_from <sub>'`
        to scope them.

        Returns:
            A complete Fish completion script.
        """
        var s = String("# Fish completions for " + self.name + "\n")
        s += "# Generated by ArgMojo\n\n"

        # Root-level options.
        s += self._fish_options_for(self.name, "")
        # Built-in options.
        s += String(
            "complete -c ",
            self.name,
            " -s h -l help -d 'Show this help message'\n",
        )
        s += String(
            "complete -c ", self.name, " -s V -l version -d 'Show version'\n"
        )
        if self._completions_enabled and not self._completions_is_subcommand:
            s += String(
                "complete -c ",
                self.name,
                " -l ",
                self._completions_name,
                " -r -a 'bash zsh fish'",
                " -d 'Generate shell completion script'\n",
            )

        # Subcommands.
        var _comp_is_sub = (
            self._completions_enabled and self._completions_is_subcommand
        )
        if len(self.subcommands) > 0 or _comp_is_sub:
            # Condition: no subcommand seen yet.
            var sub_names = String("")
            for i in range(len(self.subcommands)):
                if (
                    not self.subcommands[i]._is_help_subcommand
                    and not self.subcommands[i]._is_hidden
                ):
                    if sub_names:
                        sub_names += " "
                    sub_names += self.subcommands[i].name
                    for _ai in range(len(self.subcommands[i]._command_aliases)):
                        sub_names += (
                            " " + self.subcommands[i]._command_aliases[_ai]
                        )
            if _comp_is_sub:
                if sub_names:
                    sub_names += " "
                sub_names += self._completions_name
            var no_sub_cond = "__fish_seen_subcommand_from " + sub_names

            for i in range(len(self.subcommands)):
                if (
                    self.subcommands[i]._is_help_subcommand
                    or self.subcommands[i]._is_hidden
                ):
                    continue
                var sub = self.subcommands[i].copy()
                # Register the subcommand itself.
                s += String(
                    "complete -c ",
                    self.name,
                    " -n 'not ",
                    no_sub_cond,
                    "'",
                    " -f -a '",
                    sub.name,
                    "'",
                )
                if sub.description:
                    s += String(
                        " -d '", self._fish_escape(sub.description), "'"
                    )
                s += "\n"
                # Register each alias as a completable name.
                for _ai in range(len(sub._command_aliases)):
                    s += String(
                        "complete -c ",
                        self.name,
                        " -n 'not ",
                        no_sub_cond,
                        "'",
                        " -f -a '",
                        sub._command_aliases[_ai],
                        "'",
                    )
                    if sub.description:
                        s += String(
                            " -d '", self._fish_escape(sub.description), "'"
                        )
                    s += "\n"

                # Subcommand-specific options.
                var sub_cond = "__fish_seen_subcommand_from " + sub.name
                for _ai in range(len(sub._command_aliases)):
                    sub_cond += " " + sub._command_aliases[_ai]
                s += self._fish_options_for(
                    self.name, sub_cond, persistent_only=True
                )
                # Iterate sub.arguments for subcommand's own arguments.
                for j in range(len(sub.arguments)):
                    var argument = sub.arguments[j].copy()
                    if argument._is_hidden or argument._is_positional:
                        continue
                    var line = "complete -c " + self.name
                    line += String(" -n '", sub_cond, "'")
                    if argument._short_name:
                        line += " -s " + argument._short_name
                    if argument._long_name:
                        line += " -l " + argument._long_name
                    if not argument._is_flag and not argument._is_count:
                        line += " -r"
                    if len(argument._choice_values) > 0:
                        var choices = String("")
                        for k in range(len(argument._choice_values)):
                            if choices:
                                choices += " "
                            choices += argument._choice_values[k]
                        line += String(" -a '", choices, "'")
                    if argument.help_text:
                        line += String(
                            " -d '", self._fish_escape(argument.help_text), "'"
                        )
                    s += line + "\n"

            # Completions subcommand entry.
            if _comp_is_sub:
                var cname = self._completions_name
                s += String(
                    "complete -c ",
                    self.name,
                    " -n 'not ",
                    no_sub_cond,
                    "'",
                    " -f -a '",
                    cname,
                    "'",
                    " -d 'Generate shell completion script'\n",
                )
                s += String(
                    "complete -c ",
                    self.name,
                    " -n '__fish_seen_subcommand_from ",
                    cname,
                    "'",
                    " -r -a 'bash zsh fish'\n",
                )
        return s

    def _fish_options_for(
        self,
        command_name: String,
        condition: String,
        persistent_only: Bool = False,
    ) -> String:
        """Generates `complete` lines for this command's own arguments.

        Args:
            command_name: The top-level command name (for `complete -c`).
            condition: Fish condition string (empty for root-level).
            persistent_only: When True, only emit persistent arguments.

        Returns:
            Lines of `complete` commands for non-hidden, non-positional arguments.
        """
        var s = String("")
        for i in range(len(self.arguments)):
            ref argument = self.arguments[i]
            if argument._is_hidden or argument._is_positional:
                continue
            if persistent_only and not argument._is_persistent:
                continue
            var line = "complete -c " + command_name
            if condition:
                line += String(" -n '", condition, "'")
            if argument._short_name:
                line += " -s " + argument._short_name
            if argument._long_name:
                line += " -l " + argument._long_name
            if not argument._is_flag and not argument._is_count:
                line += " -r"
            if len(argument._choice_values) > 0:
                var choices = String("")
                for k in range(len(argument._choice_values)):
                    if choices:
                        choices += " "
                    choices += argument._choice_values[k]
                line += String(" -a '", choices, "'")
            if argument.help_text:
                line += String(
                    " -d '", self._fish_escape(argument.help_text), "'"
                )
            s += line + "\n"
        return s

    def _fish_escape(self, text: String) -> String:
        """Escapes single quotes in text for Fish shell strings.

        Args:
            text: The text to escape.

        Returns:
            The escaped text with `'` replaced by `\\'`.
        """
        var result = String("")
        for ch in text.codepoint_slices():
            if ch == "'":
                result += "\\'"
            else:
                result += ch
        return result

    def _completion_zsh(self) -> String:
        """Generates a Zsh completion script using `_arguments`.

        Returns:
            A complete Zsh completion script.
        """
        var s = String("#compdef " + self.name + "\n")
        s += String("# Zsh completions for ", self.name, "\n")
        s += "# Generated by ArgMojo\n\n"

        # If there are subcommands, generate a dispatcher function.
        var has_subcommands = False
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                has_subcommands = True
                break
        if self._completions_enabled and self._completions_is_subcommand:
            has_subcommands = True

        if has_subcommands:
            s += self._zsh_with_subcommands()
        else:
            s += self._zsh_simple()

        s += String("compdef _", self.name, " ", self.name, "\n")
        return s

    def _zsh_simple(self) -> String:
        """Generates a simple Zsh completion function (no subcommands).

        Returns:
            The function body string.
        """
        var s = String("_" + self.name + "() {\n")
        s += "  _arguments \\\n"
        # User-defined arguments.
        for i in range(len(self.arguments)):
            ref argument = self.arguments[i]
            if argument._is_hidden:
                continue
            if argument._is_positional:
                continue
            s += String("    ", self._zsh_argument_spec(argument), " \\\n")
        # Built-in options.
        s += "    '(- *)'{-h,--help}'[Show this help message]' \\\n"
        if self._completions_enabled and not self._completions_is_subcommand:
            s += "    '(- *)'{-V,--version}'[Show version]' \\\n"
            s += String(
                "    '--",
                self._completions_name,
                "[Generate shell completion script]:shell:(bash zsh fish)'\n",
            )
        else:
            s += "    '(- *)'{-V,--version}'[Show version]'\n"
        s += "}\n\n"
        return s

    def _zsh_with_subcommands(self) -> String:
        """Generates a Zsh completion function with subcommand dispatch.

        Returns:
            The function body string with subcommand handling.
        """
        var s = String("_" + self.name + "() {\n")
        s += "  local -a commands\n"
        s += "  commands=(\n"
        for i in range(len(self.subcommands)):
            if (
                self.subcommands[i]._is_help_subcommand
                or self.subcommands[i]._is_hidden
            ):
                continue
            var sub = self.subcommands[i].copy()
            var desc = self._zsh_escape(
                sub.description
            ) if sub.description else ""
            s += String("    '", sub.name, ":", desc, "'\n")
            # Add aliases as separate entries pointing to same description.
            for _ai in range(len(sub._command_aliases)):
                s += String(
                    "    '", sub._command_aliases[_ai], ":", desc, "'\n"
                )
        if self._completions_enabled and self._completions_is_subcommand:
            s += String(
                "    '",
                self._completions_name,
                ":Generate shell completion script'\n",
            )
        s += "  )\n\n"

        s += "  _arguments -C \\\n"
        # Root-level options.
        for i in range(len(self.arguments)):
            ref argument = self.arguments[i]
            if argument._is_hidden or argument._is_positional:
                continue
            s += String("    ", self._zsh_argument_spec(argument), " \\\n")
        s += "    '(- *)'{-h,--help}'[Show this help message]' \\\n"
        s += "    '(- *)'{-V,--version}'[Show version]' \\\n"
        if self._completions_enabled and not self._completions_is_subcommand:
            s += String(
                "    '--",
                self._completions_name,
                (
                    "[Generate shell completion"
                    " script]:shell:(bash zsh fish)' \\\n"
                ),
            )
        s += "    '1:command:->cmd' \\\n"
        s += "    '*::arg:->arguments'\n\n"

        s += "  case $state in\n"
        s += "    cmd)\n"
        s += "      _describe -t commands 'command' commands\n"
        s += "      ;;\n"
        s += "    arguments)\n"
        s += "      case $words[1] in\n"
        for i in range(len(self.subcommands)):
            if (
                self.subcommands[i]._is_help_subcommand
                or self.subcommands[i]._is_hidden
            ):
                continue
            var sub = self.subcommands[i].copy()
            # Build pattern: name|alias1|alias2
            var zsh_pat = sub.name
            for _ai in range(len(sub._command_aliases)):
                zsh_pat += "|" + sub._command_aliases[_ai]
            s += String("        ", zsh_pat, ")\n")
            s += "          _arguments \\\n"
            for j in range(len(sub.arguments)):
                var argument = sub.arguments[j].copy()
                if argument._is_hidden:
                    continue
                if argument._is_positional:
                    continue
                s += String(
                    "            ", self._zsh_argument_spec(argument), " \\\n"
                )
            s += "            '(- *)'{-h,--help}'[Show this help message]'\n"
            s += "          ;;\n"

        if self._completions_enabled and self._completions_is_subcommand:
            s += String("        ", self._completions_name, ")\n")
            s += (
                "          _arguments \\\n"
                "            '1:shell:(bash zsh fish)'\n"
            )
            s += "          ;;\n"

        s += "      esac\n"
        s += "      ;;\n"
        s += "  esac\n"
        s += "}\n\n"
        return s

    def _zsh_argument_spec(self, argument: Argument) -> String:
        """Builds a single `_arguments` spec string for an argument.

        Args:
            argument: The argument to generate a spec for.

        Returns:
            A `_arguments`-compatible spec string, e.g.
            `'--verbose[Enable verbose output]'`.
        """
        var spec = String("")
        var desc = self._zsh_escape(
            argument.help_text
        ) if argument.help_text else ""

        if argument._short_name and argument._long_name:
            # Grouped short+long form.
            spec += String(
                "'(-",
                argument._short_name,
                " --",
                argument._long_name,
                ")'",
                "{-",
                argument._short_name,
                ",--",
                argument._long_name,
                "}",
            )
        elif argument._long_name:
            spec += "'--" + argument._long_name
        elif argument._short_name:
            spec += "'-" + argument._short_name

        if argument._short_name and argument._long_name:
            # Description + value spec.
            spec += String("'[", desc, "]")
            if not argument._is_flag and not argument._is_count:
                if len(argument._choice_values) > 0:
                    var choices = String("")
                    for k in range(len(argument._choice_values)):
                        if choices:
                            choices += " "
                        choices += argument._choice_values[k]
                    spec += String(":value:(", choices, ")")
                else:
                    var mv = (
                        argument._value_name if argument._value_name else argument.name
                    )
                    spec += String(":", mv, ":")
            spec += "'"
        else:
            if not argument._is_flag and not argument._is_count:
                if len(argument._choice_values) > 0:
                    var choices = String("")
                    for k in range(len(argument._choice_values)):
                        if choices:
                            choices += " "
                        choices += argument._choice_values[k]
                    spec += String("[", desc, "]:value:(", choices, ")'")
                else:
                    var mv = (
                        argument._value_name if argument._value_name else argument.name
                    )
                    spec += String("[", desc, "]:", mv, ":'")
            else:
                spec += String("[", desc, "]'")

        return spec

    def _zsh_escape(self, text: String) -> String:
        """Escapes special characters in text for Zsh completion specs.

        Escapes `[`, `]`, `'`, and `:` which have special meaning
        in `_arguments` spec syntax.

        Args:
            text: The text to escape.

        Returns:
            The escaped text.
        """
        var result = String("")
        for ch in text.codepoint_slices():
            if ch == "[" or ch == "]":
                result += "\\" + String(ch)
            elif ch == "'":
                result += "'\"'\"'"
            elif ch == ":":
                result += "\\:"
            else:
                result += String(ch)
        return result

    def _completion_bash(self) -> String:
        """Generates a Bash completion script using `complete -F`.

        Returns:
            A complete Bash completion script.
        """
        var fn_name = String("_", self.name, "_completion")
        var s = String("# Bash completions for " + self.name + "\n")
        s += "# Generated by ArgMojo\n\n"
        s += fn_name + "() {\n"
        s += '  local cur="${COMP_WORDS[COMP_CWORD]}"\n'
        s += '  local prev="${COMP_WORDS[COMP_CWORD-1]}"\n'

        # Check if there are subcommands.
        var has_subcommands = False
        for i in range(len(self.subcommands)):
            if (
                not self.subcommands[i]._is_help_subcommand
                and not self.subcommands[i]._is_hidden
            ):
                has_subcommands = True
                break
        if self._completions_enabled and self._completions_is_subcommand:
            has_subcommands = True

        if has_subcommands:
            s += self._bash_with_subcommands()
        else:
            s += self._bash_simple()

        s += "}\n\n"
        s += String("complete -F ", fn_name, " ", self.name, "\n")
        return s

    def _bash_simple(self) -> String:
        """Generates the body of a simple Bash completion function.

        Returns:
            The case/COMPREPLY logic for a command with no subcommands.
        """
        # Collect all option words.
        var words = String("--help --version")
        if self._completions_enabled and not self._completions_is_subcommand:
            words += " --" + self._completions_name
        for i in range(len(self.arguments)):
            ref argument = self.arguments[i]
            if argument._is_hidden or argument._is_positional:
                continue
            if argument._long_name:
                words += " --" + argument._long_name
            if argument._short_name:
                words += " -" + argument._short_name

        # Handle value completion for prev.
        var s = self._bash_prev_cases()
        s += '  COMPREPLY=($(compgen -W "' + words + '" -- "$cur"))\n'
        return s

    def _bash_with_subcommands(self) -> String:
        """Generates the body of a Bash completion function with subcommands.

        Uses `COMP_WORDS` scanning to detect which subcommand is active,
        then scopes completions accordingly.

        Returns:
            The completion logic body string.
        """
        # Collect subcommand names.
        var sub_names = String("")
        for i in range(len(self.subcommands)):
            if (
                self.subcommands[i]._is_help_subcommand
                or self.subcommands[i]._is_hidden
            ):
                continue
            if sub_names:
                sub_names += " "
            sub_names += self.subcommands[i].name
            for _ai in range(len(self.subcommands[i]._command_aliases)):
                sub_names += " " + self.subcommands[i]._command_aliases[_ai]
        if self._completions_enabled and self._completions_is_subcommand:
            if sub_names:
                sub_names += " "
            sub_names += self._completions_name

        var s = String("")
        # Root-level options.
        var root_words = String("--help --version")
        if self._completions_enabled and not self._completions_is_subcommand:
            root_words += " --" + self._completions_name
        for i in range(len(self.arguments)):
            ref argument = self.arguments[i]
            if argument._is_hidden or argument._is_positional:
                continue
            if argument._long_name:
                root_words += " --" + argument._long_name
            if argument._short_name:
                root_words += " -" + argument._short_name

        # Detect subcommand in COMP_WORDS.
        s += "  local subcmd=''\n"
        s += "  for ((i=1; i<COMP_CWORD; i++)); do\n"
        s += "    case ${COMP_WORDS[i]} in\n"
        s += String("      ", sub_names.replace(" ", "|"), ")\n")
        s += "        subcmd=${COMP_WORDS[i]}\n"
        s += "        break\n"
        s += "        ;;\n"
        s += "    esac\n"
        s += "  done\n\n"

        s += "  if [[ -z $subcmd ]]; then\n"
        # Root-level $prev choices completion.
        s += self._bash_prev_cases_for_arguments(self.arguments, "    ")
        s += String(
            '    COMPREPLY=($(compgen -W "',
            root_words,
            " ",
            sub_names,
            '" -- "$cur"))\n',
        )
        s += "    return\n"
        s += "  fi\n\n"

        s += "  case $subcmd in\n"
        for i in range(len(self.subcommands)):
            if (
                self.subcommands[i]._is_help_subcommand
                or self.subcommands[i]._is_hidden
            ):
                continue
            var sub = self.subcommands[i].copy()
            var sub_words = String("--help")
            for j in range(len(sub.arguments)):
                var argument = sub.arguments[j].copy()
                if argument._is_hidden or argument._is_positional:
                    continue
                if argument._long_name:
                    sub_words += " --" + argument._long_name
                if argument._short_name:
                    sub_words += " -" + argument._short_name
            # Build pattern: name|alias1|alias2
            var bash_pat = sub.name
            for _ai in range(len(sub._command_aliases)):
                bash_pat += "|" + sub._command_aliases[_ai]
            s += String("    ", bash_pat, ")\n")
            # Subcommand-level $prev choices completion.
            s += self._bash_prev_cases_for_arguments(sub.arguments, "      ")
            s += (
                '      COMPREPLY=($(compgen -W "'
                + sub_words
                + '" -- "$cur"))\n'
            )
            s += "      ;;\n"
        if self._completions_enabled and self._completions_is_subcommand:
            s += String("    ", self._completions_name, ")\n")
            s += '      COMPREPLY=($(compgen -W "bash zsh fish" -- "$cur"))\n'
            s += "      ;;\n"
        s += "  esac\n"
        return s

    def _bash_prev_cases(self) -> String:
        """Generates `case $prev` blocks for options with choices.

        When the previous word is an option that has a fixed set of
        choices, completes those values.

        Returns:
            A `case`/`esac` block string, or empty if no choices.
        """
        var has_choices = (
            self._completions_enabled and not self._completions_is_subcommand
        )
        if not has_choices:
            for i in range(len(self.arguments)):
                if (
                    not self.arguments[i]._is_hidden
                    and not self.arguments[i]._is_positional
                    and len(self.arguments[i]._choice_values) > 0
                ):
                    has_choices = True
                    break

        if not has_choices:
            return ""

        var s = String("  case $prev in\n")
        if self._completions_enabled and not self._completions_is_subcommand:
            s += String("    --", self._completions_name, ")\n")
            s += '      COMPREPLY=($(compgen -W "bash zsh fish" -- "$cur"))\n'
            s += "      return\n"
            s += "      ;;\n"
        for i in range(len(self.arguments)):
            ref argument = self.arguments[i]
            if (
                argument._is_hidden
                or argument._is_positional
                or len(argument._choice_values) == 0
            ):
                continue
            var pattern = String("")
            if argument._long_name:
                pattern += "--" + argument._long_name
            if argument._short_name:
                if pattern:
                    pattern += "|"
                pattern += "-" + argument._short_name
            var choices = String("")
            for k in range(len(argument._choice_values)):
                if choices:
                    choices += " "
                choices += argument._choice_values[k]
            s += String("    ", pattern, ")\n")
            s += '      COMPREPLY=($(compgen -W "' + choices + '" -- "$cur"))\n'
            s += "      return\n"
            s += "      ;;\n"
        s += "  esac\n"
        return s

    def _bash_prev_cases_for_arguments(
        self, arguments: List[Argument], indent: String
    ) -> String:
        """Generates `case $prev` blocks for a given list of arguments.

        Used by `_bash_with_subcommands()` to emit choice-value
        completion for both root-level and subcommand-level options.

        Args:
            arguments: The argument list to scan for choice-bearing options.
            indent: Whitespace prefix for each emitted line.

        Returns:
            A `case`/`esac` block string, or empty if no choices.
        """
        var has_choices = False
        for i in range(len(arguments)):
            if (
                not arguments[i]._is_hidden
                and not arguments[i]._is_positional
                and len(arguments[i]._choice_values) > 0
            ):
                has_choices = True
                break
        if not has_choices:
            return ""

        var s = indent + "case $prev in\n"
        for i in range(len(arguments)):
            var argument = arguments[i].copy()
            if (
                argument._is_hidden
                or argument._is_positional
                or len(argument._choice_values) == 0
            ):
                continue
            var pattern = String("")
            if argument._long_name:
                pattern += "--" + argument._long_name
            if argument._short_name:
                if pattern:
                    pattern += "|"
                pattern += "-" + argument._short_name
            var choices = String("")
            for k in range(len(argument._choice_values)):
                if choices:
                    choices += " "
                choices += argument._choice_values[k]
            s += String(indent, "  ", pattern, ")\n")
            s += (
                indent
                + '    COMPREPLY=($(compgen -W "'
                + choices
                + '" -- "$cur"))\n'
            )
            s += indent + "    return\n"
            s += indent + "    ;;\n"
        s += indent + "esac\n"
        return s

    def write_to[W: Writer](self, mut writer: W):
        """Writes the string representation to a writer.

        Parameters:
            W: The writer type.

        Args:
            writer: The writer to write to.
        """
        writer.write("Command(name='")
        writer.write(self.name)
        writer.write("', arguments=")
        writer.write(String(len(self.arguments)))
        writer.write(")")
