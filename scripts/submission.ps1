<#
Quest Ledger data submissions.

  validate  Checks an issue body and writes a reply for the issue.
  merge     Validates, then adds the records to data/observations.txt and rebuilds data/SharedData.lua.
  build     Only rebuilds data/SharedData.lua from data/observations.txt.

Privacy: only the parsed numbers (quest ID, quest and player level, group size, XP, money, item IDs, faction letter)
are ever stored. Nothing else from the issue is saved, and the reply never quotes the issue text,
so anything a player pasted by mistake is not repeated anywhere.

Works in Windows PowerShell 5.1 and PowerShell 7.
#>
param(
    [Parameter(Mandatory = $true)][ValidateSet('validate', 'merge', 'build')][string] $Mode,
    [string] $BodyFile,
    [string] $CommentFile = 'comment.md',
    [string] $ResultFile = 'result.txt',
    [string] $Root = (Split-Path -Parent $PSScriptRoot)
)

Set-StrictMode -Version 2
$ErrorActionPreference = 'Stop'

$ObservationsPath = Join-Path $Root 'data/observations.txt'
$LuaPath = Join-Path $Root 'data/SharedData.lua'

# Plausibility limits. Anything outside them is rejected.
$MaxQuestID = 999999
$MaxLevel = 63
$MaxGroup = 40
$MaxXP = 200000
$MaxMoney = 10000000      # 1000 gold in copper
$MaxItemID = 9999999
$MaxCount = 1000
$MaxItems = 12
$MaxQuests = 5000         # per submission
$Fields = 'l', 'g', 'x', 'm', 'n', 't', 'r', 'c', 'f', 'v', 'z', 's', 'e', 'w', 'o', 'p', 'k', 'd'
$MaxSpots = 12
$MaxNpcID = 9999999
$MaxMapID = 99999

function Get-Checksum([string[]] $lines) {
    $sum = 0
    foreach ($line in $lines) {
        foreach ($b in [Text.Encoding]::UTF8.GetBytes($line + "`n")) { $sum = ($sum + $b) % 65536 }
    }
    return $sum
}

function Test-Int([string] $value, [int] $min, [int] $max) {
    if ($value -notmatch '^\d{1,9}$') { return $false }
    $n = [long]$value
    return ($n -ge $min -and $n -le $max)
}

# Item list "1234x2+5678" -> canonical string, or $null when invalid.
function ConvertTo-ItemList([string] $value) {
    $parts = $value -split '\+'
    if ($parts.Count -gt $MaxItems) { return $null }
    $out = @()
    foreach ($p in $parts) {
        if ($p -notmatch '^(\d{1,7})(?:x(\d{1,4}))?$') { return $null }
        $id = $Matches[1]; $count = $Matches[2]
        if (-not (Test-Int $id 1 $MaxItemID)) { return $null }
        if ($count) {
            if (-not (Test-Int $count 1 $MaxCount)) { return $null }
            if ([int]$count -gt 1) { $out += ('{0}x{1}' -f [int]$id, [int]$count); continue }
        }
        $out += [string][int]$id
    }
    return ($out -join '+')
}

# "42.0,65.3" (map coordinates 0-100, one decimal) -> canonical string, or $null when invalid.
function ConvertTo-Spot([string] $value) {
    if ($value -notmatch '^(\d{1,3})\.(\d),(\d{1,3})\.(\d)$') { return $null }
    $x = [int]$Matches[1] + [int]$Matches[2] / 10; $y = [int]$Matches[3] + [int]$Matches[4] / 10
    if ($x -gt 100 -or $y -gt 100) { return $null }
    return ('{0}.{1},{2}.{3}' -f [int]$Matches[1], $Matches[2], [int]$Matches[3], $Matches[4])
}

# One quest line -> ordered dictionary of canonical field values, or $null when invalid.
function ConvertFrom-QuestLine([string] $line) {
    $tokens = $line -split ' '
    if ($tokens[0] -notmatch '^Q(\d{1,6})$') { return $null }
    $id = $Matches[1]
    if (-not (Test-Int $id 1 $MaxQuestID)) { return $null }
    $rec = [ordered]@{ id = [int]$id }
    for ($t = 1; $t -lt $tokens.Count; $t++) {
        if ($tokens[$t] -notmatch '^([lgxmntrcfvzsewopkd])=(\S+)$') { return $null }
        $key = $Matches[1]; $value = $Matches[2]
        if ($rec.Contains($key)) { return $null }
        switch ($key) {
            'l' { if (-not (Test-Int $value 1 $MaxLevel)) { return $null }; $rec[$key] = [string][int]$value }
            'g' { if (-not (Test-Int $value 1 $MaxGroup)) { return $null }; $rec[$key] = [string][int]$value }
            'm' { if (-not (Test-Int $value 1 $MaxMoney)) { return $null }; $rec[$key] = [string][int]$value }
            'f' { if ($value -cnotmatch '^(A|H|AH)$') { return $null }; $rec[$key] = $value }
            # The NPC the quest was taken from (friendly to the reporting faction) and the map it was on.
            'v' { if (-not (Test-Int $value 1 $MaxNpcID)) { return $null }; $rec[$key] = [string][int]$value }
            'z' { if (-not (Test-Int $value 1 $MaxMapID)) { return $null }; $rec[$key] = [string][int]$value }
            # The hand-in NPC, and the lowest player level the quest was offered at.
            'e' { if (-not (Test-Int $value 1 $MaxNpcID)) { return $null }; $rec[$key] = [string][int]$value }
            'o' { if (-not (Test-Int $value 1 $MaxLevel)) { return $null }; $rec[$key] = [string][int]$value }
            # Minutes of play the objectives took (at most 10 hours).
            'd' { if (-not (Test-Int $value 1 600)) { return $null }; $rec[$key] = [string][int]$value }
            # Where the quest was taken (x,y on map z) and where it was handed in (map:x,y).
            's' { $xy = ConvertTo-Spot $value; if (-not $xy) { return $null }; $rec[$key] = $xy }
            'w' {
                if ($value -notmatch '^(\d{1,5}):(.+)$') { return $null }
                $map = $Matches[1]; $xy = ConvertTo-Spot $Matches[2]
                if (-not (Test-Int $map 1 $MaxMapID) -or -not $xy) { return $null }
                $rec[$key] = '{0}:{1}' -f [int]$map, $xy
            }
            # Quests handed in just before this one was first offered (prerequisite candidates).
            'p' {
                $ids = $value -split '\+'
                if ($ids.Count -gt 5) { return $null }
                foreach ($i in $ids) { if (-not (Test-Int $i 1 $MaxQuestID)) { return $null } }
                $rec[$key] = (($ids | ForEach-Object { [string][int]$_ }) -join '+')
            }
            # Where objective progress counted: objective@map:x,y, joined with +.
            'k' {
                $parts = $value -split '\+'
                if ($parts.Count -gt $MaxSpots) { return $null }
                $out = @()
                foreach ($part in $parts) {
                    if ($part -notmatch '^(\d{1,2})@(\d{1,5}):(.+)$') { return $null }
                    $n = $Matches[1]; $map = $Matches[2]; $xy = ConvertTo-Spot $Matches[3]
                    if (-not (Test-Int $n 1 10) -or -not (Test-Int $map 1 $MaxMapID) -or -not $xy) { return $null }
                    $out += ('{0}@{1}:{2}' -f [int]$n, [int]$map, $xy)
                }
                $rec[$key] = ($out -join '+')
            }
            'n' {
                # Money paid at max level (XP turned into gold), with that level.
                if ($value -notmatch '^(\d{1,8})@(\d{1,2})$') { return $null }
                $money = $Matches[1]; $at = $Matches[2]
                if (-not (Test-Int $money 1 $MaxMoney) -or -not (Test-Int $at 1 $MaxLevel)) { return $null }
                $rec[$key] = '{0}@{1}' -f [int]$money, [int]$at
            }
            't' {
                # A turn-in: player level, XP received, money received (either may be 0).
                if ($value -notmatch '^(\d{1,2}):(\d{1,6}):(\d{1,8})$') { return $null }
                $at = $Matches[1]; $xp = $Matches[2]; $money = $Matches[3]
                if (-not (Test-Int $at 1 $MaxLevel) -or -not (Test-Int $xp 0 $MaxXP) -or -not (Test-Int $money 0 $MaxMoney)) { return $null }
                $rec[$key] = '{0}:{1}:{2}' -f [int]$at, [int]$xp, [int]$money
            }
            'x' {
                if ($value -notmatch '^(\d{1,6})(?:@(\d{1,2}))?$') { return $null }
                $xp = $Matches[1]; $at = $Matches[2]
                if (-not (Test-Int $xp 1 $MaxXP)) { return $null }
                if ($at) {
                    if (-not (Test-Int $at 1 $MaxLevel)) { return $null }
                    $rec[$key] = '{0}@{1}' -f [int]$xp, [int]$at
                } else {
                    $rec[$key] = [string][int]$xp
                }
            }
            default {
                $items = ConvertTo-ItemList $value
                if (-not $items) { return $null }
                $rec[$key] = $items
            }
        }
    }
    # The addon only exports quests with XP, money or rewards.
    if (-not ($rec.Contains('x') -or $rec.Contains('m') -or $rec.Contains('n') -or $rec.Contains('t') -or
              $rec.Contains('r') -or $rec.Contains('c'))) { return $null }
    return $rec
}

# Finds every export block in the text. Returns records, problems and header details.
function Read-Submission([string] $text) {
    $result = [ordered]@{ Records = [ordered]@{}; Flights = [ordered]@{}; Levels = [ordered]@{}; NotOffered = [ordered]@{}; Pace = New-Object Collections.ArrayList; Entrances = [ordered]@{}; Blocks = New-Object Collections.ArrayList; SeenLines = @{}; Problems = New-Object Collections.ArrayList; Exports = 0; Versions = @{}; Clients = @{}; Locales = @{} }
    $lines = ($text -replace "`r", '') -split "`n"
    $inBlock = $false
    $body = $null
    $blockNo = 0
    foreach ($raw in $lines) {
        $line = $raw.Trim()
        if ($line -match '^QLX\d') {
            if ($inBlock) { [void]$result.Problems.Add("Export $blockNo has no END line, so the text was probably cut off. It was skipped.") }
            $blockNo++
            if ($line -notmatch '^QLX1 addon=([0-9A-Za-z.\-]{1,20}) client=(\d{1,6}|\?) locale=([A-Za-z]{4}|\?)$') {
                [void]$result.Problems.Add("Export ${blockNo}: the first line is not a Quest Ledger 1.5 export header. Please update Quest Ledger and export again.")
                $inBlock = $false
                continue
            }
            $result.Versions[$Matches[1]] = $true
            $result.Clients[$Matches[2]] = $true
            $result.Locales[$Matches[3]] = $true
            $inBlock = $true
            $body = New-Object Collections.ArrayList
            continue
        }
        if (-not $inBlock) { continue }   # form headings, code fences, the consent tick box
        if ($line -match '^END n=(\d{1,6}) sum=(\d{1,5})$') {
            $inBlock = $false
            $n = [int]$Matches[1]; $sum = [int]$Matches[2]
            if ($n -ne $body.Count -or $sum -ne (Get-Checksum ([string[]]$body.ToArray()))) {
                [void]$result.Problems.Add("Export ${blockNo}: the text was changed or only partly copied (the check line does not match). Please copy it again with Ctrl+C in the game. It was skipped.")
                continue
            }
            if ($body.Count -gt $MaxQuests) {
                [void]$result.Problems.Add("Export ${blockNo}: too many lines. It was skipped.")
                continue
            }
            $result.Exports++
            # Each export block is its own player's report (a "Records for others" player's
            # export carries other players' blocks after their own), so quests count per block.
            $blockRecords = [ordered]@{}
            [void]$result.Blocks.Add($blockRecords)
            $lineNo = 0
            foreach ($q in $body) {
                $lineNo++
                if ($q -match '^F(\d{1,6})>(\d{1,6}) s=(\d{1,4}) n=(\d{1,4})$') {
                    # A flight: from and to flight master node IDs, average seconds over n flights.
                    $secs = [int]$Matches[3]
                    if ($Matches[1] -ne $Matches[2] -and $secs -ge 10 -and $secs -le 3600) {
                        $result.Flights[$Matches[1] + '>' + $Matches[2]] = $secs
                    } else {
                        [void]$result.Problems.Add("Export ${blockNo}, line ${lineNo}: not a valid flight. It was skipped.")
                    }
                    continue
                }
                if ($q -match '^L(\d{1,2}) c=([A-Z]{3,12}) r=([A-Za-z]{3,20}) k=(\d{1,6}):(\d{1,9}) q=(\d{1,5}):(\d{1,9}) f=(\d{1,7}) p=(\d{1,7})$') {
                    # Levelling stats of one character for one finished level.
                    $lv = [int]$Matches[1]; $play = [int]$Matches[9]
                    if ($lv -ge 1 -and $lv -le 59 -and $play -ge 60 -and $play -le 172800 -and [int]$Matches[8] -le $play) {
                        $result.Levels[('{0} {1} {2}' -f $Matches[2], $Matches[3], $lv)] = @([int]$Matches[4], [long]$Matches[5], [int]$Matches[6], [long]$Matches[7], [int]$Matches[8], $play)
                    } else {
                        [void]$result.Problems.Add("Export ${blockNo}, line ${lineNo}: not a valid level record. It was skipped.")
                    }
                    continue
                }
                if ($q -match '^P f=(\d{2,4}) m=(\d{2,4})$') {
                    # Outdoor pace of one player in yards per second x100: on foot, mounted.
                    $f = [int]$Matches[1]; $m = [int]$Matches[2]
                    if ($f -ge 200 -and $f -le 1500 -and $m -ge $f -and $m -le 4000) {
                        [void]$result.Pace.Add(@($f, $m))
                    } else {
                        [void]$result.Problems.Add("Export ${blockNo}, line ${lineNo}: not a valid pace record. It was skipped.")
                    }
                    continue
                }
                if ($q -match '^N(\d{1,7}) l=(\d{1,2})$') {
                    # The quest giver stood there but did not offer this quest at this level.
                    $lv = [int]$Matches[2]
                    if ($lv -ge 1 -and $lv -le $MaxLevel) {
                        $result.NotOffered[[string][int]$Matches[1]] = $lv
                    } else {
                        [void]$result.Problems.Add("Export ${blockNo}, line ${lineNo}: not a valid not-offered record. It was skipped.")
                    }
                    continue
                }
                if ($q -match "^G(\d{1,7}) m=(\d{1,6}) x=(\d{1,2}(?:\.\d)?) y=(\d{1,2}(?:\.\d)?) d=([A-Za-z'_:-]{2,48})$") {
                    # A dungeon entrance: where the player stood as the loading screen into it began
                    # (confirmed by two of their own zone-ins). Only the game's map position and the
                    # dungeon's name; nothing about the player.
                    $ex = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
                    $ey = [double]::Parse($Matches[4], [Globalization.CultureInfo]::InvariantCulture)
                    if ($ex -gt 0 -and $ex -lt 100 -and $ey -gt 0 -and $ey -lt 100) {
                        $result.Entrances[$Matches[1]] = @([int]$Matches[2], $ex, $ey, ($Matches[5] -replace '_', ' '))
                    } else {
                        [void]$result.Problems.Add("Export ${blockNo}, line ${lineNo}: not a valid dungeon entrance. It was skipped.")
                    }
                    continue
                }
                $rec = ConvertFrom-QuestLine $q
                if (-not $rec) {
                    [void]$result.Problems.Add("Export ${blockNo}, quest line ${lineNo}: not a valid record. It was skipped.")
                } else {
                    $result.Records[[string]$rec.id] = $rec   # a later line for the same quest wins
                    # The same record can reach a carrier from one player more than once
                    # (relayed by several players). An identical line is one report, not two.
                    if (-not $result.SeenLines.ContainsKey($q)) {
                        $result.SeenLines[$q] = $true
                        $blockRecords[[string]$rec.id] = $rec
                    }
                }
            }
            continue
        }
        if ($line -ne '') { [void]$body.Add($line) }
    }
    if ($inBlock) { [void]$result.Problems.Add("Export $blockNo has no END line, so the text was probably cut off. It was skipped.") }
    if ($blockNo -eq 0) { [void]$result.Problems.Add('No Quest Ledger export was found. The text starts with QLX1 and ends with an END line.') }
    return $result
}

# observations.txt: "<questID> <field> <value> <count>" per line, sorted. Each approved submission
# adds one to the count of every value it reports.
function Read-Observations {
    $obs = @{}
    if (-not (Test-Path $ObservationsPath)) { return $obs }
    foreach ($line in [IO.File]::ReadAllLines($ObservationsPath)) {
        if ($line -match '^(\d+) ([lgxmntrcfvzsewopkd]) (\S+) (\d+)$') {
            $id = [int]$Matches[1]
            if (-not $obs.ContainsKey($id)) { $obs[$id] = @{} }
            if (-not $obs[$id].ContainsKey($Matches[2])) { $obs[$id][$Matches[2]] = @{} }
            $obs[$id][$Matches[2]][$Matches[3]] = [int]$Matches[4]
        }
    }
    return $obs
}

function Write-Observations($obs) {
    $out = New-Object Collections.ArrayList
    [void]$out.Add('# Quest Ledger shared observations: <quest ID> <field> <value> <times reported>')
    [void]$out.Add('# Fields: l level, g group size, x XP@player level, m money (copper), n money at max level@level,')
    [void]$out.Add('#         t turn-in level:XP:money, r rewards, c reward choices, f faction (A/H),')
    [void]$out.Add('#         v quest giver NPC ID, z map ID where the quest was taken, s its x,y there,')
    [void]$out.Add('#         e hand-in NPC ID, w hand-in map:x,y, o lowest level offered at,')
    [void]$out.Add('#         p quest handed in just before it was offered, k objective@map:x,y where progress counted,')
    [void]$out.Add('#         d minutes of play its objectives took')
    foreach ($id in ($obs.Keys | Sort-Object)) {
        foreach ($f in $Fields) {
            if (-not $obs[$id].ContainsKey($f)) { continue }
            foreach ($v in ($obs[$id][$f].Keys | Sort-Object)) {
                [void]$out.Add(('{0} {1} {2} {3}' -f $id, $f, $v, $obs[$id][$f][$v]))
            }
        }
    }
    $dir = Split-Path -Parent $ObservationsPath
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir | Out-Null }
    [IO.File]::WriteAllText($ObservationsPath, (($out -join "`n") + "`n"))
}

function Add-Observations($obs, $records) {
    foreach ($rec in $records.Values) {
        $id = $rec.id
        if (-not $obs.ContainsKey($id)) { $obs[$id] = @{} }
        foreach ($f in $Fields) {
            if (-not $rec.Contains($f)) { continue }
            if ($f -eq 'f') {
                # Count each faction on its own, so Alliance and Horde reports add up.
                $values = @($rec[$f].ToCharArray() | ForEach-Object { [string]$_ })
            } elseif ($f -eq 'p' -or $f -eq 'k') {
                # Each candidate and each spot is counted on its own, so reports add up.
                $values = @($rec[$f] -split '\+')
            } else {
                $values = @($rec[$f])
            }
            if (-not $obs[$id].ContainsKey($f)) { $obs[$id][$f] = @{} }
            foreach ($v in $values) {
                if ($obs[$id][$f].ContainsKey($v)) { $obs[$id][$f][$v]++ } else { $obs[$id][$f][$v] = 1 }
            }
        }
    }
}

# Most reported value; ties go to the smallest number, then the first in text order.
function Get-Winner($votes) {
    $best = $null
    foreach ($v in $votes.Keys) {
        if ($null -eq $best) { $best = $v; continue }
        $a = $votes[$v]; $b = $votes[$best]
        if ($a -gt $b) { $best = $v; continue }
        if ($a -lt $b) { continue }
        $na = 0; $nb = 0
        $numeric = [long]::TryParse($v, [ref]$na) -and [long]::TryParse($best, [ref]$nb)
        if (($numeric -and $na -lt $nb) -or (-not $numeric -and [string]::CompareOrdinal($v, $best) -lt 0)) { $best = $v }
    }
    return $best
}

# XP drops once a player out-levels a quest, so the report from the lowest player level is the full XP.
function Get-XPWinner($votes) {
    $withLevel = @($votes.Keys | Where-Object { $_ -match '@' })
    if ($withLevel.Count -eq 0) { return Get-Winner $votes }
    $lowest = ($withLevel | ForEach-Object { [int]($_ -split '@')[1] } | Measure-Object -Minimum).Minimum
    $subset = @{}
    foreach ($v in $withLevel) { if ([int]($v -split '@')[1] -eq $lowest) { $subset[$v] = $votes[$v] } }
    return Get-Winner $subset
}

function ConvertTo-LuaItems([string] $value) {
    $items = foreach ($p in ($value -split '\+')) {
        $id, $count = $p -split 'x'
        if (-not $count) { $count = 1 }
        '{{link="item:{0}",count={1}}}' -f $id, $count
    }
    return '{' + ($items -join ',') + '}'
}

# flights.txt: "<from node>><to node> <seconds> <times reported>" per line, sorted.
$FlightsPath = Join-Path $Root 'data/flights.txt'
function Read-Flights {
    $fl = @{}
    if (-not (Test-Path $FlightsPath)) { return $fl }
    foreach ($line in [IO.File]::ReadAllLines($FlightsPath)) {
        if ($line -match '^(\d+>\d+) (\d+) (\d+)$') {
            if (-not $fl.ContainsKey($Matches[1])) { $fl[$Matches[1]] = @{} }
            $fl[$Matches[1]][$Matches[2]] = [int]$Matches[3]
        }
    }
    return $fl
}

function Write-Flights($fl) {
    $out = New-Object Collections.ArrayList
    [void]$out.Add('# Quest Ledger shared flight times: <from node>><to node> <seconds> <times reported>')
    foreach ($k in ($fl.Keys | Sort-Object)) {
        foreach ($v in ($fl[$k].Keys | Sort-Object { [int]$_ })) { [void]$out.Add(('{0} {1} {2}' -f $k, $v, $fl[$k][$v])) }
    }
    [IO.File]::WriteAllText($FlightsPath, (($out -join "`n") + "`n"))
}

# levels.txt: "<class> <race> <level> <kills> <kill XP> <turn-ins> <quest XP> <fight s> <play s> <reports>", summed.
$LevelsPath = Join-Path $Root 'data/levels.txt'
function Add-Levels($levels) {
    $sum = @{}
    if (Test-Path $LevelsPath) {
        foreach ($line in [IO.File]::ReadAllLines($LevelsPath)) {
            $p = $line -split ' '
            if ($p.Count -eq 10 -and $line -notmatch '^#') { $sum[($p[0..2] -join ' ')] = @($p[3..9] | ForEach-Object { [long]$_ }) }
        }
    }
    foreach ($k in $levels.Keys) {
        $v = @($levels[$k]) + @(1)
        if ($sum.ContainsKey($k)) { for ($i = 0; $i -lt 7; $i++) { $sum[$k][$i] += $v[$i] } } else { $sum[$k] = @($v | ForEach-Object { [long]$_ }) }
    }
    $out = New-Object Collections.ArrayList
    [void]$out.Add('# Quest Ledger levelling stats: <class> <race> <level> <kills> <kill XP> <turn-ins> <quest XP> <fight s> <play s> <reports>')
    foreach ($k in ($sum.Keys | Sort-Object)) { [void]$out.Add($k + ' ' + ($sum[$k] -join ' ')) }
    [IO.File]::WriteAllText($LevelsPath, (($out -join "`n") + "`n"))
}

# pace.txt: "<on foot yd/s x100> <mounted yd/s x100>" per report. The median ratio of at least
# two reports becomes ns.SharedMountFactor (how much faster a mount is than running).
$PacePath = Join-Path $Root 'data/pace.txt'
$PaceReports = 2
function Read-Pace {
    $all = New-Object Collections.ArrayList
    if (Test-Path $PacePath) {
        foreach ($line in [IO.File]::ReadAllLines($PacePath)) { if ($line -match '^(\d+) (\d+)$') { [void]$all.Add(@([int]$Matches[1], [int]$Matches[2])) } }
    }
    return ,$all
}
function Add-Pace($reports) {
    $all = Read-Pace
    foreach ($r in $reports) { [void]$all.Add($r) }
    $out = New-Object Collections.ArrayList
    [void]$out.Add('# Quest Ledger outdoor pace: <on foot yd/s x100> <mounted yd/s x100>, one line per report')
    foreach ($r in $all) { [void]$out.Add(('{0} {1}' -f $r[0], $r[1])) }
    [IO.File]::WriteAllText($PacePath, (($out -join "`n") + "`n"))
}

# notoffered.txt: "<questID> <highest level it was not offered at> <reports>" per line, sorted.
# Two reports make it shared: the route then leaves that quest out for everyone.
$NotOfferedPath = Join-Path $Root 'data/notoffered.txt'
$NotOfferedReports = 2
$NotOfferedAbove = 3     # levels above the quest at which one report is enough
function Read-NotOffered {
    $no = @{}
    if (-not (Test-Path $NotOfferedPath)) { return $no }
    foreach ($line in [IO.File]::ReadAllLines($NotOfferedPath)) {
        if ($line -match '^(\d+) (\d+) (\d+)$') { $no[[int]$Matches[1]] = @([int]$Matches[2], [int]$Matches[3]) }
    }
    return $no
}

function Add-NotOffered($reports) {
    $no = Read-NotOffered
    foreach ($k in $reports.Keys) {
        $id = [int]$k; $lv = [int]$reports[$k]
        if ($no.ContainsKey($id)) { $no[$id] = @([math]::Max($no[$id][0], $lv), ($no[$id][1] + 1)) } else { $no[$id] = @($lv, 1) }
    }
    $out = New-Object Collections.ArrayList
    [void]$out.Add('# Quest Ledger: quests a giver did not offer: <questID> <highest level> <reports>')
    foreach ($id in ($no.Keys | Sort-Object)) { [void]$out.Add(('{0} {1} {2}' -f $id, $no[$id][0], $no[$id][1])) }
    [IO.File]::WriteAllText($NotOfferedPath, (($out -join "`n") + "`n"))
}

# entrances.txt: "<instance ID> <map> <x> <y> <reports> <name>" per line. A report within
# $EntranceNear map units of a known spot on the same map counts for it; else it is a new spot.
# Two reports make a spot shared.
$EntrancesPath = Join-Path $Root 'data/entrances.txt'
$EntranceReports = 2
$EntranceNear = 1.5
function Read-Entrances {
    $list = New-Object Collections.ArrayList
    if (-not (Test-Path $EntrancesPath)) { return ,$list }
    foreach ($line in [IO.File]::ReadAllLines($EntrancesPath)) {
        if ($line -match '^(\d+) (\d+) ([\d.]+) ([\d.]+) (\d+) (.+)$') {
            [void]$list.Add([pscustomobject]@{ Id = [int]$Matches[1]; Map = [int]$Matches[2]
                X = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
                Y = [double]::Parse($Matches[4], [Globalization.CultureInfo]::InvariantCulture)
                N = [int]$Matches[5]; Name = $Matches[6] })
        }
    }
    return ,$list
}
function Add-Entrances($reports) {
    $list = Read-Entrances
    foreach ($k in @($reports.Keys)) {
        $r = $reports[$k]
        $id = [int]$k; $m = [int]$r[0]; $x = [double]$r[1]; $y = [double]$r[2]; $name = [string]$r[3]
        $hit = $null
        foreach ($e in $list) {
            if ($e.Id -eq $id -and $e.Map -eq $m -and [math]::Sqrt([math]::Pow($e.X - $x, 2) + [math]::Pow($e.Y - $y, 2)) -le $EntranceNear) { $hit = $e; break }
        }
        if ($hit) {
            $n = $hit.N
            $hit.X = [math]::Round(($hit.X * $n + $x) / ($n + 1), 1)
            $hit.Y = [math]::Round(($hit.Y * $n + $y) / ($n + 1), 1)
            $hit.N = $n + 1
        } else {
            [void]$list.Add([pscustomobject]@{ Id = $id; Map = $m; X = $x; Y = $y; N = 1; Name = $name })
        }
    }
    $out = New-Object Collections.ArrayList
    [void]$out.Add('# Quest Ledger dungeon entrances: <instance ID> <map> <x> <y> <reports> <name>')
    foreach ($e in ($list | Sort-Object Id, @{ Expression = 'N'; Descending = $true })) {
        [void]$out.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0} {1} {2:0.0} {3:0.0} {4} {5}', $e.Id, $e.Map, $e.X, $e.Y, $e.N, $e.Name))
    }
    [IO.File]::WriteAllText($EntrancesPath, (($out -join "`n") + "`n"))
}

function Write-Lua($obs, $fl) {
    $out = New-Object Collections.ArrayList
    [void]$out.Add('-- Quest Ledger shared quest data, generated from data/observations.txt.')
    [void]$out.Add('-- Do not edit by hand: changes are overwritten by the next submission.')
    [void]$out.Add('local _, ns = ...')
    [void]$out.Add('ns.SharedQuests = {')
    foreach ($id in ($obs.Keys | Sort-Object)) {
        $o = $obs[$id]
        $parts = @()
        if ($o.ContainsKey('l')) { $parts += 'lvl=' + (Get-Winner $o['l']) }
        if ($o.ContainsKey('g')) { $parts += 'grp=' + (Get-Winner $o['g']) }
        if ($o.ContainsKey('x')) {
            $xp, $at = (Get-XPWinner $o['x']) -split '@'
            $parts += 'xp=' + $xp
            if ($at) { $parts += 'xpLvl=' + $at }
        }
        if ($o.ContainsKey('m')) { $parts += 'money=' + (Get-Winner $o['m']) }
        if ($o.ContainsKey('n')) {
            # Reports from the highest max level win (the cap could rise), then the most reported.
            $top = ($o['n'].Keys | ForEach-Object { [int]($_ -split '@')[1] } | Measure-Object -Maximum).Maximum
            $subset = @{}
            foreach ($v in $o['n'].Keys) { if ([int]($v -split '@')[1] -eq $top) { $subset[$v] = $o['n'][$v] } }
            $money, $at = (Get-Winner $subset) -split '@'
            $parts += 'moneyMax=' + $money
            $parts += 'moneyMaxLvl=' + $at
        }
        if ($o.ContainsKey('r')) { $parts += 'rew=' + (ConvertTo-LuaItems (Get-Winner $o['r'])) }
        if ($o.ContainsKey('c')) { $parts += 'choice=' + (ConvertTo-LuaItems (Get-Winner $o['c'])) }
        if ($o.ContainsKey('v')) { $parts += 'giver=' + (Get-Winner $o['v']) }
        if ($o.ContainsKey('z')) { $parts += 'zm=' + (Get-Winner $o['z']) }
        if ($o.ContainsKey('s')) { $gx, $gy = (Get-Winner $o['s']) -split ','; $parts += 'gx=' + $gx; $parts += 'gy=' + $gy }
        if ($o.ContainsKey('e')) { $parts += 'ender=' + (Get-Winner $o['e']) }
        if ($o.ContainsKey('w')) {
            $em, $exy = (Get-Winner $o['w']) -split ':'
            $ex, $ey = $exy -split ','
            $parts += 'em=' + $em; $parts += 'ex=' + $ex; $parts += 'ey=' + $ey
        }
        if ($o.ContainsKey('o')) {
            # Offered at this level, so the required level is at most the lowest one reported.
            $parts += 'offLvl=' + (($o['o'].Keys | ForEach-Object { [int]$_ } | Measure-Object -Minimum).Minimum)
        }
        if ($o.ContainsKey('d')) {
            # Quest time: the middle of all reports (one very slow or fast player does not move it).
            $all = @()
            foreach ($k in $o['d'].Keys) { for ($i = 0; $i -lt $o['d'][$k]; $i++) { $all += [int]$k } }
            $all = @($all | Sort-Object)
            $parts += 'mins=' + $all[[int][math]::Floor(($all.Count - 1) / 2)]
        }
        if ($o.ContainsKey('f')) {
            $fac = @()
            if ($o['f'].ContainsKey('A')) { $fac += 'Alliance=true' }
            if ($o['f'].ContainsKey('H')) { $fac += 'Horde=true' }
            $parts += 'fac={' + ($fac -join ',') + '}'
        }
        [void]$out.Add(('[{0}]={{{1}}},' -f $id, ($parts -join ',')))
    }
    [void]$out.Add('}')
    # Flight times between flight masters: the middle of all reports, in seconds.
    [void]$out.Add('ns.SharedFlights = {')
    if ($fl) {
        foreach ($k in ($fl.Keys | Sort-Object)) {
            $all = @()
            foreach ($v in $fl[$k].Keys) { for ($i = 0; $i -lt $fl[$k][$v]; $i++) { $all += [int]$v } }
            $all = @($all | Sort-Object)
            [void]$out.Add(('["{0}"]={1},' -f $k, $all[[int][math]::Floor(($all.Count - 1) / 2)]))
        }
    }
    [void]$out.Add('}')
    # Quests givers did not offer, reported by at least two submissions: quest -> highest level.
    [void]$out.Add('ns.SharedEntrances = {')
    $seenEntrance = @{}
    foreach ($e in ((Read-Entrances) | Sort-Object Id, @{ Expression = 'N'; Descending = $true })) {
        if ($e.N -ge $EntranceReports -and -not $seenEntrance.ContainsKey($e.Id)) {
            $seenEntrance[$e.Id] = $true
            $nm = ($e.Name -replace '\\', '') -replace '"', ''
            [void]$out.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, '["{0}"]={{{1},{2:0.0},{3:0.0}}},', $nm, $e.Map, $e.X, $e.Y))
        }
    }
    [void]$out.Add('}')
    # Kill and quest XP per 10-level band from every finished level players shared: the route
    # learns from it how much of levelling comes from kills (band -> {kill XP, quest XP, levels}).
    [void]$out.Add('ns.SharedKillXP = {')
    if (Test-Path $LevelsPath) {
        $band = @{}
        foreach ($line in [IO.File]::ReadAllLines($LevelsPath)) {
            $p = $line -split ' '
            if ($p.Count -eq 10 -and $line -notmatch '^#') {
                $b = [int]([math]::Floor([int]$p[2] / 10) * 10)
                if (-not $band.ContainsKey($b)) { $band[$b] = @([long]0, [long]0, 0) }
                $band[$b][0] += [long]$p[4]; $band[$b][1] += [long]$p[6]; $band[$b][2] += 1
            }
        }
        foreach ($b in ($band.Keys | Sort-Object)) { [void]$out.Add(('[{0}]={{{1},{2},{3}}},' -f $b, $band[$b][0], $band[$b][1], $band[$b][2])) }
    }
    [void]$out.Add('}')
    $pace = Read-Pace
    if ($pace.Count -ge $PaceReports) {
        $ratios = @($pace | ForEach-Object { $_[1] / $_[0] } | Sort-Object)
        $mid = if ($ratios.Count % 2) { $ratios[($ratios.Count - 1) / 2] } else { ($ratios[$ratios.Count / 2 - 1] + $ratios[$ratios.Count / 2]) / 2 }
        [void]$out.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, 'ns.SharedMountFactor = {0:0.00}', $mid))
    }
    [void]$out.Add('ns.SharedNotOffered = {')
    $no = Read-NotOffered
    foreach ($id in ($no.Keys | Sort-Object)) {
        # One report is enough when it came 3+ levels above the quest's level (it should clearly
        # have been offered); reports below the quest's level are the level lock and never count.
        $ql = $null
        if ($obs -and $obs.ContainsKey($id) -and $obs[$id].ContainsKey('l')) { $ql = [int](Get-Winner $obs[$id]['l']) }
        if ($null -ne $ql -and $no[$id][0] -lt $ql) { continue }
        $sure = $no[$id][1] -ge $NotOfferedReports -or ($null -ne $ql -and $no[$id][0] -ge $ql + $NotOfferedAbove)
        if ($sure) { [void]$out.Add(('[{0}]={1},' -f $id, $no[$id][0])) }
    }
    [void]$out.Add('}')
    [IO.File]::WriteAllText($LuaPath, (($out -join "`n") + "`n"))
}

# Money checks for the maintainer, above all for max level, where XP is paid as gold:
#   a turn-in below max level pays the quest's own money (m),
#   a turn-in at max level pays the max-level money (n), which is at least m,
#   and (n - m) / XP at max level is a gold-per-XP rate that should be alike for every quest.
# Returns warnings and the rates found.
$MaxPlayerLevel = 60
function Get-XPAtLevel([int] $fullXP, [int] $questLevel, [int] $playerLevel) {
    $diff = $playerLevel - $questLevel
    if ($diff -le 5) { return $fullXP }
    $factor = @{ 6 = 0.8; 7 = 0.6; 8 = 0.4; 9 = 0.2 }[$diff]
    if ($null -eq $factor) { $factor = 0.1 }
    return [math]::Floor($fullXP * $factor / 5 + 0.5) * 5
}

function Get-MoneyChecks($records) {
    $warnings = New-Object Collections.ArrayList
    $rates = New-Object Collections.ArrayList
    foreach ($rec in $records.Values) {
        $id = $rec.id
        $m = $null; $n = $null; $nAt = $null
        if ($rec.Contains('m')) { $m = [long]$rec['m'] }
        if ($rec.Contains('n')) { $parts = $rec['n'] -split '@'; $n = [long]$parts[0]; $nAt = [int]$parts[1] }
        if ($null -ne $n -and $null -ne $m -and $n -lt $m) {
            [void]$warnings.Add("Quest ${id}: money at max level ($n) is lower than the quest's own money ($m).")
        }
        if ($rec.Contains('t')) {
            $parts = $rec['t'] -split ':'
            $tLevel = [int]$parts[0]; $tMoney = [long]$parts[2]
            if ($null -ne $nAt -and $tLevel -eq $nAt -and $tMoney -ne $n) {
                [void]$warnings.Add("Quest ${id}: the turn-in at level $tLevel paid $tMoney, but the max-level money is $n.")
            }
            if ($tLevel -lt $MaxPlayerLevel -and $null -ne $m -and $tMoney -gt 0 -and $tMoney -ne $m) {
                [void]$warnings.Add("Quest ${id}: the turn-in at level $tLevel paid $tMoney, but the quest's own money is $m.")
            }
            if ($tLevel -ge $MaxPlayerLevel -and $null -eq $n -and $tMoney -gt 0) {
                [void]$warnings.Add("Quest ${id}: a turn-in at level $tLevel has no max-level money.")
            }
        }
        # The rate needs the full XP: an XP report from no more than 5 levels above the quest.
        if ($null -ne $n -and $rec.Contains('x') -and $rec.Contains('l')) {
            $parts = $rec['x'] -split '@'
            $questLevel = [int]$rec['l']
            if ($parts.Count -eq 2 -and [int]$parts[1] -le $questLevel + 5) {
                $xpAtMax = Get-XPAtLevel ([int]$parts[0]) $questLevel $nAt
                if ($xpAtMax -ge 100) {
                    $rate = ($n - $(if ($null -ne $m) { $m } else { 0 })) / $xpAtMax
                    # The same money at max level as below it: this quest pays no extra for the
                    # XP it no longer gives. That happens, so it is no warning and no rate.
                    if ($null -ne $m -and $n -eq $m) { continue }
                    [void]$rates.Add($rate)
                    if ($rate -le 0 -or $rate -gt 50) {
                        [void]$warnings.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, "Quest {0}: max-level money gives {1:0.0} copper per XP, which is implausible.", $id, $rate))
                    }
                }
            }
        }
    }
    return @{ Warnings = $warnings; Rates = $rates }
}

function Write-Reply([string[]] $lines, [string] $result) {
    [IO.File]::WriteAllText($CommentFile, (($lines -join "`n") + "`n"))
    [IO.File]::WriteAllText($ResultFile, $result)
}

if ($Mode -eq 'build') {
    Write-Lua (Read-Observations) (Read-Flights)
    Write-Host "Rebuilt $LuaPath"
    return
}

if (-not $BodyFile -or -not (Test-Path $BodyFile)) { throw 'BodyFile is required for validate and merge.' }
$sub = Read-Submission ([IO.File]::ReadAllText($BodyFile))
$count = $sub.Records.Count
$flightCount = $sub.Flights.Count
$levelCount = $sub.Levels.Count
$notOfferedCount = $sub.NotOffered.Count
$entranceCount = $sub.Entrances.Count
$paceCount = $sub.Pace.Count
$noun = if ($count -eq 1) { 'quest record' } else { 'quest records' }
$details = 'Quest Ledger {0}, client {1}, {2}' -f (($sub.Versions.Keys | Sort-Object) -join '/'), (($sub.Clients.Keys | Sort-Object) -join '/'), (($sub.Locales.Keys | Sort-Object) -join '/')

$reply = New-Object Collections.ArrayList
$problems = @($sub.Problems | Select-Object -First 20)
$more = $sub.Problems.Count - $problems.Count

if ($count -eq 0 -and $flightCount -eq 0 -and $levelCount -eq 0 -and $notOfferedCount -eq 0 -and $entranceCount -eq 0 -and $paceCount -eq 0) {
    [void]$reply.Add('**No quest records could be read from this submission.**')
    [void]$reply.Add('')
    foreach ($p in $problems) { [void]$reply.Add("- $p") }
    if ($more -gt 0) { [void]$reply.Add("- ...and $more more.") }
    [void]$reply.Add('')
    [void]$reply.Add('In game, click **Share data** in the Quest Ledger window (or type `/ql export all`), press Ctrl+C, then edit this issue and paste the text again. It is checked again automatically.')
    Write-Reply $reply 'invalid'
    Write-Host "Invalid: $($sub.Problems.Count) problems"
    return
}

if ($Mode -eq 'validate') {
    [void]$reply.Add("**Thank you!** This submission has **$count** valid $noun ($details).")
    if ($flightCount -gt 0) { [void]$reply.Add("It also has **$flightCount** flight times.") }
    if ($levelCount -gt 0) { [void]$reply.Add("It also has levelling stats for **$levelCount** levels.") }
    if ($notOfferedCount -gt 0) { [void]$reply.Add("It also reports **$notOfferedCount** quests a quest giver did not offer.") }
    if ($entranceCount -gt 0) { [void]$reply.Add("It also has **$entranceCount** dungeon entrances.") }
    [void]$reply.Add('')
    $held = $false
    [void]$reply.Add('It is added to the shared database automatically within a few hours, unless a maintainer holds it for review. Only the quest numbers are stored; nothing else from this issue is saved.')
    $withMoney = @($sub.Records.Values | Where-Object { $_.Contains('m') -or $_.Contains('n') -or $_.Contains('t') }).Count
    if ($withMoney -gt 0) {
        $checks = Get-MoneyChecks $sub.Records
        [void]$reply.Add('')
        [void]$reply.Add("**Money checks** ($withMoney quests with money):")
        if ($checks.Rates.Count -gt 0) {
            $sorted = @($checks.Rates | Sort-Object)
            $median = $sorted[[math]::Floor(($sorted.Count - 1) / 2)]
            [void]$reply.Add([string]::Format([Globalization.CultureInfo]::InvariantCulture, "- Max level: about {0:0.0} copper per XP, from {1} quests (range {2:0.0} to {3:0.0}).", $median, $sorted.Count, $sorted[0], $sorted[-1]))
        }
        if ($checks.Warnings.Count -eq 0) {
            [void]$reply.Add('- The money values agree with each other.')
        } else {
            $held = $true
            foreach ($w in @($checks.Warnings | Select-Object -First 15)) { [void]$reply.Add("- $w") }
            if ($checks.Warnings.Count -gt 15) { [void]$reply.Add("- ...and $($checks.Warnings.Count - 15) more.") }
        }
    }
    if ($problems.Count -gt 0) {
        [void]$reply.Add('')
        [void]$reply.Add('Some parts were skipped:')
        foreach ($p in $problems) { [void]$reply.Add("- $p") }
        if ($more -gt 0) { [void]$reply.Add("- ...and $more more.") }
    }
    if ($held) {
        [void]$reply.Add('')
        [void]$reply.Add('Because of the money warnings, a maintainer reviews this submission before it is added.')
    }
    Write-Reply $reply $(if ($held) { 'review' } else { 'valid' })
    Write-Host "Valid: $count records, $($sub.Problems.Count) problems"
    return
}

# merge
$obs = Read-Observations
$new = @($sub.Records.Keys | Where-Object { -not $obs.ContainsKey([int]$_) }).Count
foreach ($block in $sub.Blocks) { Add-Observations $obs $block }
Write-Observations $obs
$fl = Read-Flights
foreach ($k in $sub.Flights.Keys) {
    $v = [string]$sub.Flights[$k]
    if (-not $fl.ContainsKey($k)) { $fl[$k] = @{} }
    if ($fl[$k].ContainsKey($v)) { $fl[$k][$v]++ } else { $fl[$k][$v] = 1 }
}
if ($flightCount -gt 0) { Write-Flights $fl }
if ($levelCount -gt 0) { Add-Levels $sub.Levels }
if ($notOfferedCount -gt 0) { Add-NotOffered $sub.NotOffered }
if ($entranceCount -gt 0) { Add-Entrances $sub.Entrances }
if ($paceCount -gt 0) { Add-Pace $sub.Pace }
Write-Lua $obs $fl
[void]$reply.Add("**Added to the shared database:** $count $noun, $new of them new. Thank you for contributing!")
if ($flightCount -gt 0) { [void]$reply.Add("Also $flightCount flight times.") }
[void]$reply.Add('')
[void]$reply.Add('They will be included in the next Quest Ledger release.')
Write-Reply $reply 'merged'
Write-Host "Merged: $count records, $new new"
