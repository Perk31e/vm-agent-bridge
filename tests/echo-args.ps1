# Used by Test-JobHelpers.ps1: prints every argument on a line of its own.
$args | ForEach-Object { "[$_]" }
