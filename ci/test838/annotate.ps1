# Posts text as an annotation on the run, as those can be read without signing in to GitHub.
function Write-Annotation([string]$Level, [string]$Title, [string[]]$Lines) {
    $text = $Lines -join "`n"
    if ($text.Length -gt 3500) { $text = $text.Substring(0, 3500) + "`n[cut]" }
    $text = $text.Replace('%', '%25').Replace("`r", '').Replace("`n", '%0A')
    Write-Host "::$Level title=${Title}::$text"
}
