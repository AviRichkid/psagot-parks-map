<#
  סנכרון חודשי: רשימת גני השעשועים של מתקני פסגות
  ------------------------------------------------
  1. מוריד את כל הנקודות ממפת Google My Maps (קובץ KML).
  2. מפרק כל נקודה ליישוב, שם גן, שנת הקמה, קישור וויז ופרטים.
  3. עובר על כל עמודי הפרויקטים באתר ולוקח מכל אחד את קישור "נווט לגן" (וויז).
  4. מקשר פרויקט לגן כשהנקודה של הוויז בפרויקט נמצאת עד matchRadiusMeters מטר מהגן במפה.
     התאמות ידניות (projectOverrides) גוברות. גן שמתאים ליותר מפרויקט אחד לא מקושר, ונרשם ביומן לבדיקה.
  5. כותב parks.json שרכיב הרשימה באתר טוען, ויומן sync-log.txt.

  הרצה (Windows PowerShell 5.1 או PowerShell 7 בכל מערכת):
    pwsh -File sync-parks.ps1 -OutDir <תיקייה שהאתר מגיש ממנה את parks.json>
  מומלץ להריץ פעם בחודש (Task Scheduler / cron).
#>
param(
  [string]$ConfigFile = (Join-Path $PSScriptRoot 'sync-config.json'),
  [string]$OutDir = $PSScriptRoot,
  [int]$DelayMs = 250
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$utf8 = New-Object Text.UTF8Encoding $false
$cfg = [IO.File]::ReadAllText($ConfigFile, [Text.Encoding]::UTF8) | ConvertFrom-Json
$log = New-Object Collections.Generic.List[string]
function Log($m) { $log.Add($m); Write-Host $m }
function MapOf($obj) { $h = @{}; if ($obj) { $obj.PSObject.Properties | % { $h[$_.Name] = $_.Value } }; $h }
$cityNorm = MapOf $cfg.cityNormalize
$hoodCity = MapOf $cfg.neighborhoodToCity
$nameOv = MapOf $cfg.nameOverrides
$nameFix = MapOf $cfg.nameFixes
$projOv = MapOf $cfg.projectOverrides
$noYear = @($cfg.noYearFor)

function Get-Text($url) {
  for ($try = 1; $try -le 3; $try++) {
    try {
      $wc = New-Object Net.WebClient
      $wc.Encoding = [Text.Encoding]::UTF8
      $wc.Headers.Add('User-Agent', 'Mozilla/5.0 (parks-sync)')
      return $wc.DownloadString($url)
    } catch { if ($try -eq 3) { throw }; Start-Sleep -Seconds (2 * $try) }
  }
}
$B = [char]0x200E + [char]0x200F + [char]0x202A + [char]0x202B + [char]0x202C + [char]0x202D + [char]0x202E
function Clean($s) { if ($null -eq $s) { return '' }; (($s -replace "[$B]", '' -replace ' ', ' ' -replace '[\uD83C-\uDBFF][\uDC00-\uDFFF]', '' -replace '‍', '') -replace '\s+', ' ').Trim() }

# ---------- geohash / distance ----------
$b32 = '0123456789bcdefghjkmnpqrstuvwxyz'
function GeoDecode([string]$gh) {
  $lat = @(-90.0, 90.0); $lon = @(-180.0, 180.0); $even = $true
  foreach ($ch in $gh.ToCharArray()) {
    $cd = $b32.IndexOf($ch); if ($cd -lt 0) { return $null }
    foreach ($bm in 16, 8, 4, 2, 1) {
      $bit = ($cd -band $bm) -ne 0
      if ($even) { $mid = ($lon[0] + $lon[1]) / 2; if ($bit) { $lon[0] = $mid } else { $lon[1] = $mid } }
      else { $mid = ($lat[0] + $lat[1]) / 2; if ($bit) { $lat[0] = $mid } else { $lat[1] = $mid } }
      $even = -not $even
    }
  }
  , @((($lat[0] + $lat[1]) / 2), (($lon[0] + $lon[1]) / 2))
}
function WazePoint([string]$url) {
  if (-not $url) { return $null }
  $m = [regex]::Match($url, 'waze\.com/ul/h([0-9b-hjkmnp-z]{5,})'); if ($m.Success) { return GeoDecode $m.Groups[1].Value }
  $m = [regex]::Match($url, '(?:ll[.=]|to=ll\.|q=)(-?[\d.]+)(?:%2C|,)(-?[\d.]+)'); if ($m.Success) { return , @([double]$m.Groups[1].Value, [double]$m.Groups[2].Value) }
  $null
}
function NormLink([string]$u) { if (-not $u) { return '' }; ($u.Trim().ToLower() -replace '^https?://(www\.)?', '' -replace '[/.]+$', '') }
function Dist($a1, $o1, $a2, $o2) {
  $R = 6371000; $t = [math]::PI / 180; $dA = ($a2 - $a1) * $t; $dO = ($o2 - $o1) * $t
  $h = [math]::Pow([math]::Sin($dA / 2), 2) + [math]::Cos($a1 * $t) * [math]::Cos($a2 * $t) * [math]::Pow([math]::Sin($dO / 2), 2)
  2 * $R * [math]::Asin([math]::Sqrt($h))
}

# ---------- 1. map ----------
Log "Downloading map KML..."
[xml]$kml = Get-Text $cfg.mapKmlUrl
$ns = New-Object Xml.XmlNamespaceManager($kml.NameTable); $ns.AddNamespace('k', 'http://www.opengis.net/kml/2.2')
$parks = New-Object Collections.Generic.List[object]
foreach ($pm in $kml.SelectNodes('//k:Placemark', $ns)) {
  $raw = Clean ($pm.SelectSingleNode('k:name', $ns).InnerText)
  $dn = $pm.SelectSingleNode('k:description', $ns); $desc = if ($dn) { $dn.InnerText } else { '' }
  $cn = $pm.SelectSingleNode('.//k:coordinates', $ns); if (-not $cn) { continue }
  $c = $cn.InnerText.Trim() -split ','; $lon = [double]$c[0]; $lat = [double]$c[1]

  # name -> city + park
  $fixed = $raw; foreach ($k in $nameFix.Keys) { $fixed = $fixed.Replace($k, $nameFix[$k]) }
  $city = ''; $park = $fixed
  if ($nameOv.ContainsKey($raw)) { $city = $nameOv[$raw][0]; $park = $nameOv[$raw][1] }
  else {
    $m = [regex]::Match($fixed, '^(.*\S)\s*[-,]\s*([^-,]+)$')
    if ($m.Success) { $park = $m.Groups[1].Value.Trim(); $city = $m.Groups[2].Value.Trim() }
  }
  if ($cityNorm.ContainsKey($city)) { $city = $cityNorm[$city] }
  if ($hoodCity.ContainsKey($city)) { $park = "$park ($city)"; $city = $hoodCity[$city] }
  if (-not $city) { $city = 'ללא יישוב'; Log "WARN no locality: $raw" }

  # description -> links, year, details
  $d = $desc -replace '<img[^>]*>', '' -replace '<br\s*/?>', ' | ' -replace '<[^>]+>', ''
  $d = Clean ([Net.WebUtility]::HtmlDecode($d))
  $linkRx = 'https?://[^\s|]+?(?=(וויז|וייז|שנת|\s|\||$))'
  $links = @([regex]::Matches($d, $linkRx) | % { $_.Value.TrimEnd('.') } |
      ? { $_ -notmatch '^https://waze\.com/ul/?$' -and $_ -notmatch 'live-map$' })
  $d2 = [regex]::Replace($d, $linkRx, ' ')
  $year = ''; $ym = [regex]::Match($d2, '(?<!\d)(20\d{2}|20026)(?!\d)')
  if ($ym.Success -and ($noYear -notcontains $raw)) { $year = $ym.Value; if ($year -eq '20026') { $year = '2026' } }
  if ($noYear -notcontains $raw) { $d2 = [regex]::Replace($d2, '(שנת\s*(ייצור|יצור|הקמה)?|שנצ\s*יצור)?\s*[:\-]?\s*(?<!\d)(20\d{2}|20026)(?!\d)', ' ') }
  $d2 = [regex]::Replace($d2, 'ב?(וויז|וייז|ווייז|ווז)\s*:?\s*נ?', ' ')
  $d2 = $d2 -replace 'שנת הקמה\s*-?\s*(\||$)', '$1' -replace 'גן שעשועים מ\s*(\||$)', '$1'
  $parts = $d2 -split '\|' | % { ($_ -replace '\s+', ' ').Trim(' ', ':', '.', '·') } | ? { $_ -and $_ -ne 'שנת' }
  $parks.Add([pscustomobject]@{ raw = $raw; c = $city; n = ($park -replace '\s+', ' ').Trim(); y = $year
      w = if ($links.Count) { $links[0] } else { '' }; d = ($parts -join ' · '); pr = ''; lat = $lat; lon = $lon
      wpt = $null })
}
foreach ($p in $parks) { $p.wpt = WazePoint $p.w }
Log "Map points: $($parks.Count)"

# ---------- 2. projects ----------
Log "Reading project list..."
$ids = New-Object Collections.Generic.List[string]
$page = 1
while ($true) {
  $u = $cfg.siteBase + $cfg.projectsPath + $(if ($page -gt 1) { "?page=$page" } else { '' })
  $html = Get-Text $u
  $new = 0
  foreach ($m in [regex]::Matches($html, 'ContentID=(\d+)')) { $id = $m.Groups[1].Value; if (-not $ids.Contains($id)) { $ids.Add($id); $new++ } }
  if ($new -eq 0 -or $page -ge 50) { break }
  $page++; Start-Sleep -Milliseconds $DelayMs
}
Log "Projects found: $($ids.Count)"
$projects = New-Object Collections.Generic.List[object]
foreach ($id in $ids) {
  try { $html = Get-Text ($cfg.siteBase + $cfg.projectsPath + "/?ContentID=$id") } catch { Log "WARN project $id not loaded"; continue }
  $nav = ''
  foreach ($m in [regex]::Matches($html, '<a\b[^>]*href\s*=\s*"([^"]+)"[^>]*>([\s\S]{0,200}?)</a>')) {
    if ($m.Groups[2].Value -match 'נווט') { $nav = [Net.WebUtility]::HtmlDecode($m.Groups[1].Value).Trim(); break }
  }
  $t = [regex]::Match($html, '<h1[^>]*>([\s\S]*?)</h1>'); $title = Clean ([Net.WebUtility]::HtmlDecode(($t.Groups[1].Value -replace '<[^>]+>', '')))
  $projects.Add([pscustomobject]@{ id = $id; title = $title; nav = $nav; pt = (WazePoint $nav) })
  Start-Sleep -Milliseconds $DelayMs
}
Log "Projects with a Waze link: $(@($projects | ? pt).Count)"

# ---------- 3. match ----------
$radius = [double]$cfg.matchRadiusMeters
$cands = @{}
foreach ($pr in ($projects | ? pt)) {
  for ($i = 0; $i -lt $parks.Count; $i++) {
    $p = $parks[$i]
    $hit = (Dist $pr.pt[0] $pr.pt[1] $p.lat $p.lon) -le $radius
    if (-not $hit -and $p.wpt) { $hit = (Dist $pr.pt[0] $pr.pt[1] $p.wpt[0] $p.wpt[1]) -le $radius }
    if ($hit) { if (-not $cands.ContainsKey($i)) { $cands[$i] = New-Object Collections.Generic.List[string] }; if (-not $cands[$i].Contains($pr.id)) { $cands[$i].Add($pr.id) } }
  }
}
$byId = @{}; $projects | % { $byId[$_.id] = $_ }
for ($i = 0; $i -lt $parks.Count; $i++) {
  $p = $parks[$i]
  $key1 = $p.raw; $key2 = '{0}|{1:F4},{2:F4}' -f $p.raw, $p.lat, $p.lon
  $ov = $null; if ($projOv.ContainsKey($key2)) { $ov = $projOv[$key2] } elseif ($projOv.ContainsKey($key1)) { $ov = $projOv[$key1] }
  if ($null -ne $ov) { if ([int]$ov -gt 0) { $p.pr = "$($cfg.siteBase)$($cfg.projectsPath)/?ContentID=$ov" }; continue }
  if ($cands.ContainsKey($i) -and $cands[$i].Count -gt 1 -and $p.w) {
    # several projects nearby: keep the one whose Waze link is exactly the park's Waze link
    $exact = @($cands[$i] | ? { (NormLink $byId[$_].nav) -eq (NormLink $p.w) })
    if ($exact.Count -eq 1) { $cands[$i] = New-Object Collections.Generic.List[string]; $cands[$i].Add($exact[0]) }
  }
  if ($cands.ContainsKey($i)) {
    if ($cands[$i].Count -eq 1) { $p.pr = "$($cfg.siteBase)$($cfg.projectsPath)/?ContentID=$($cands[$i][0])" }
    else { Log ("CHECK more than one project for '{0}': {1}" -f $p.raw, (($cands[$i] | % { "$_ ($($byId[$_].title))" }) -join ' ; ')) }
  }
}
# projects whose Waze link matched no park
foreach ($pr in ($projects | ? pt)) {
  $used = $false; foreach ($k in $cands.Keys) { if ($cands[$k].Contains($pr.id)) { $used = $true; break } }
  if (-not $used) { Log "INFO project with Waze but no park within ${radius}m: $($pr.id) $($pr.title)" }
}

# ---------- 4. write ----------
$he = [Globalization.CultureInfo]::GetCultureInfo('he-IL')
$cmp = [StringComparer]::Create($he, $false)
$sorted = [Linq.Enumerable]::ToArray([Linq.Enumerable]::ThenBy([Linq.Enumerable]::OrderBy($parks, [Func[object, string]] { param($x) $x.c }, $cmp), [Func[object, string]] { param($x) $x.n }, $cmp))
$out = [ordered]@{
  updated = (Get-Date).ToString('yyyy-MM-dd')
  parks = @($sorted | % { [ordered]@{ c = $_.c; n = $_.n; y = $_.y; w = $_.w; d = $_.d; pr = $_.pr; lat = [math]::Round($_.lat, 6); lon = [math]::Round($_.lon, 6) } })
}
if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir | Out-Null }
$json = $out | ConvertTo-Json -Depth 4 -Compress
[IO.File]::WriteAllText((Join-Path $OutDir 'parks.json'), $json, $utf8)
Log ("Done: {0} parks, {1} with project link -> {2}" -f $sorted.Count, @($sorted | ? pr).Count, (Join-Path $OutDir 'parks.json'))
[IO.File]::WriteAllLines((Join-Path $OutDir 'sync-log.txt'), $log, $utf8)
