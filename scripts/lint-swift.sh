#!/bin/bash
set -eu
# swift-format also diagnoses layout. Keep legacy style out of the correctness gate.
report=$(mktemp)
trap 'rm -f "$report"' EXIT
if ! swift format lint --parallel "$@" >"$report" 2>&1; then
    cat "$report" >&2
    exit 1
fi
awk '
/: warning: \[(AddLines|AlwaysUseLowerCamelCase|DoNotUseSemicolons|EndOfLineComment|GroupNumericLiterals|Indentation|LineLength|NoAccessLevelOnExtensionDeclaration|OneCasePerLine|OneVariableDeclarationPerLine|OnlyOneTrailingClosureArgument|OrderedImports|RemoveLine|ReplaceForEachWithForLoop|Spacing|TrailingComma|TrailingWhitespace|UseLetInEveryBoundCaseVariable|UseShorthandTypeNames)\]/ { next }
/: (error|warning):/ { print; failed=1 }
END { exit failed }
' "$report"
