$colorCsvs = (Import-Csv -Path colors-a-f.csv) + (Import-Csv -Path colors-g-m.csv) + (Import-Csv -Path colors-n-z.csv)
$colors = $colorCsvs | ForEach-Object {
    $hex = [int]"0x$($_.Hex)"
    $red = $hex -shr 0x10 -band 0xff
    $green = $hex -shr 0x8 -band 0xff
    $blue = $hex -band 0xff
    # Relative brightness
    $brightness = (299 * $red + 587 * $green + 114 * $blue) / 1000
    [PSCustomObject]@{
        Color      = $_.Color
        Hex        = $_.Hex
        Red        = $red
        Green      = $green
        Blue       = $blue
        Brightness = $brightness
    }
}
$textcolor = ''
$rand = Get-Random -Maximum ($colors.Count - 1)
$color = $colors[$rand]
if ($color.Brightness -ge 128) { $textcolor = "`e[30m" }
Write-Host ($textcolor + "`e[48;2;{0};{1};{2}mColor of the Day:`e[0m `e[38;2;{0};{1};{2}m$($color.Color)" -f $color.Red, $color.Green, $color.Blue)
$color
