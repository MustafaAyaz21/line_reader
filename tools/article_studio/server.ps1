param(
    [int]$Port = 48731,
    [switch]$NoBrowser
)

$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$StudioDir = $PSScriptRoot
$ProjectRoot = (Resolve-Path (Join-Path $StudioDir "..\..")).Path
$ContentDir = Join-Path $ProjectRoot "content"
$ContentArticlesPath = Join-Path $ContentDir "articles.json"
$RootArticlesPath = Join-Path $ProjectRoot "articles.json"
$ContentAudioDir = Join-Path $ContentDir "audio"
$RootAudioDir = Join-Path $ProjectRoot "audio"
$ContentImagesDir = Join-Path $ContentDir "images"
$RootImagesDir = Join-Path $ProjectRoot "images"
$IndexHtmlPath = Join-Path $StudioDir "index.html"
$AdminConfigPath = Join-Path $StudioDir "admin_config.local.json"
$FirebaseServiceAccountPath = Join-Path $StudioDir "firebase_service_account.local.json"

function ConvertTo-Base64Url([byte[]]$Bytes) {
    return [Convert]::ToBase64String($Bytes).TrimEnd("=").Replace("+", "-").Replace("/", "_")
}

function Get-FirebaseAdminToken {
    if (-not (Test-Path $FirebaseServiceAccountPath)) {
        return @{ ok = $false; message = "Önce Firebase Service Account JSON dosyasını bağlayın." }
    }

    $rawSa = [System.IO.File]::ReadAllText($FirebaseServiceAccountPath, [System.Text.Encoding]::UTF8)
    $sa = $rawSa | ConvertFrom-Json
    $projectId = ([string]$sa.project_id).Trim()
    $clientEmail = ([string]$sa.client_email).Trim()
    $privateKeyPem = ([string]$sa.private_key).Trim()

    if ([string]::IsNullOrWhiteSpace($projectId) -or [string]::IsNullOrWhiteSpace($clientEmail) -or [string]::IsNullOrWhiteSpace($privateKeyPem)) {
        return @{ ok = $false; message = "Geçersiz Firebase Service Account JSON dosyası." }
    }

    $pemBody = $privateKeyPem `
        -replace "-----BEGIN PRIVATE KEY-----", "" `
        -replace "-----END PRIVATE KEY-----", "" `
        -replace "\s+", ""
    $pkcs8Bytes = [Convert]::FromBase64String($pemBody)

    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $headerJson = '{"alg":"RS256","typ":"JWT"}'
    $claimObj = @{
        iss   = $clientEmail
        scope = "https://www.googleapis.com/auth/identitytoolkit"
        aud   = "https://oauth2.googleapis.com/token"
        iat   = $now
        exp   = $now + 3600
    }
    $claimJson = ($claimObj | ConvertTo-Json -Compress)

    $headerB64 = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes($headerJson))
    $claimB64 = ConvertTo-Base64Url ([System.Text.Encoding]::UTF8.GetBytes($claimJson))
    $signingInput = "$headerB64.$claimB64"
    $signingBytes = [System.Text.Encoding]::UTF8.GetBytes($signingInput)

    $cngKey = [System.Security.Cryptography.CngKey]::Import(
        $pkcs8Bytes,
        [System.Security.Cryptography.CngKeyBlobFormat]::Pkcs8PrivateBlob
    )
    $rsa = [System.Security.Cryptography.RSACng]::new($cngKey)
    try {
        $sigBytes = $rsa.SignData(
            $signingBytes,
            [System.Security.Cryptography.HashAlgorithmName]::SHA256,
            [System.Security.Cryptography.RSASignaturePadding]::Pkcs1
        )
    } finally {
        $rsa.Dispose()
        $cngKey.Dispose()
    }

    $assertion = "$signingInput.$(ConvertTo-Base64Url $sigBytes)"
    $tokenBody = "grant_type=$([Uri]::EscapeDataString('urn:ietf:params:oauth:grant-type:jwt-bearer'))&assertion=$([Uri]::EscapeDataString($assertion))"
    $tokenRes = Invoke-RestMethod -Method Post -Uri "https://oauth2.googleapis.com/token" -ContentType "application/x-www-form-urlencoded" -Body $tokenBody -TimeoutSec 20
    if (-not $tokenRes -or [string]::IsNullOrWhiteSpace([string]$tokenRes.access_token)) {
        return @{ ok = $false; message = "Google OAuth erişim jetonu alınamadı." }
    }

    return @{
        ok          = $true
        projectId   = $projectId
        accessToken = [string]$tokenRes.access_token
    }
}

function Invoke-FirebaseDeleteUser([string]$Uid) {
    if ([string]::IsNullOrWhiteSpace($Uid)) {
        return @{ ok = $false; skipped = $true; message = "UID yok, yalnızca panelden silindi." }
    }
    $auth = Get-FirebaseAdminToken
    if (-not $auth.ok) {
        return $auth
    }
    $uri = "https://identitytoolkit.googleapis.com/v1/projects/$([Uri]::EscapeDataString($auth.projectId))/accounts:delete"
    $payload = (@{ localId = $Uid.Trim() } | ConvertTo-Json -Compress)
    Invoke-RestMethod -Method Post -Uri $uri -Headers @{ Authorization = "Bearer $($auth.accessToken)" } -ContentType "application/json; charset=utf-8" -Body $payload -TimeoutSec 20 | Out-Null
    return @{ ok = $true }
}

function Invoke-FirebaseAuthSync {
    $auth = Get-FirebaseAdminToken
    if (-not $auth.ok) {
        return $auth
    }

    $projectId = $auth.projectId
    $accessToken = $auth.accessToken
    $authHeaders = @{ Authorization = "Bearer $accessToken" }
    $allUsers = New-Object System.Collections.ArrayList
    $nextPageToken = ""

    for ($page = 0; $page -lt 40; $page++) {
        $uri = "https://identitytoolkit.googleapis.com/v1/projects/$([Uri]::EscapeDataString($projectId))/accounts:batchGet?maxResults=500"
        if (-not [string]::IsNullOrWhiteSpace($nextPageToken)) {
            $uri += "&nextPageToken=$([Uri]::EscapeDataString($nextPageToken))"
        }
        $listRes = Invoke-RestMethod -Method Get -Uri $uri -Headers $authHeaders -TimeoutSec 25
        if ($listRes -and $listRes.users) {
            foreach ($u in $listRes.users) {
                $em = ([string]$u.email).Trim().ToLowerInvariant()
                if ([string]::IsNullOrWhiteSpace($em) -or -not $em.Contains("@")) { continue }

                $providers = @()
                if ($u.providerUserInfo) {
                    foreach ($p in $u.providerUserInfo) {
                        if ($p.providerId) { $providers += ([string]$p.providerId).ToLowerInvariant() }
                    }
                }
                $hasGoogle = $providers -contains "google.com"
                $hasPassword = ($providers -contains "password") -or (-not [string]::IsNullOrWhiteSpace([string]$u.passwordHash))
                $authProv = if ($hasGoogle -and $hasPassword) {
                    "google+password"
                } elseif ($hasGoogle) {
                    "google"
                } elseif ($hasPassword) {
                    "password"
                } elseif ($providers.Count -gt 0) {
                    $providers[0]
                } else {
                    ""
                }

                [void]$allUsers.Add(@{
                    email        = $em
                    uid          = ([string]$u.localId).Trim()
                    displayName  = ([string]$u.displayName).Trim()
                    authProvider = $authProv
                })
            }
        }
        if ($listRes -and $listRes.nextPageToken) {
            $nextPageToken = [string]$listRes.nextPageToken
        } else {
            break
        }
    }

    return @{
        ok    = $true
        count = $allUsers.Count
        users = $allUsers.ToArray()
    }
}
$DefaultWorkerUrl = "https://linereader-ai.xreasayaz21.workers.dev"

$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Read-Utf8Text([string]$Path) {
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Write-Utf8Text([string]$Path, [string]$Text) {
    $parent = Split-Path -Path $Path -Parent
    if (-not (Test-Path $parent)) {
        New-Item -ItemType Directory -Path $parent -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8NoBom)
}

function Send-Response {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [string]$Body,
        [string]$ContentType = "application/json; charset=utf-8"
    )

    $Response.StatusCode = $StatusCode
    $Response.ContentType = $ContentType
    $Response.Headers["Cache-Control"] = "no-store, no-cache, must-revalidate"
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $Response.ContentLength64 = $bytes.Length
    $Response.OutputStream.Write($bytes, 0, $bytes.Length)
    $Response.OutputStream.Close()
}

function Send-JsonObject {
    param(
        [System.Net.HttpListenerResponse]$Response,
        [int]$StatusCode,
        [hashtable]$Payload
    )

    $json = $Payload | ConvertTo-Json -Depth 6 -Compress
    Send-Response -Response $Response -StatusCode $StatusCode -Body $json -ContentType "application/json; charset=utf-8"
}

function Read-RequestBody([System.Net.HttpListenerRequest]$Request) {
    $reader = New-Object System.IO.StreamReader($Request.InputStream, [System.Text.Encoding]::UTF8)
    try {
        return $reader.ReadToEnd()
    }
    finally {
        $reader.Dispose()
    }
}

function Get-ArticlesRawJson {
    if (Test-Path $ContentArticlesPath) {
        return Read-Utf8Text $ContentArticlesPath
    }
    if (Test-Path $RootArticlesPath) {
        return Read-Utf8Text $RootArticlesPath
    }
    return "{`n  `"version`": 1,`n  `"updated_at`": `"$([DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ'))`",`n  `"articles`": []`n}`n"
}

function Validate-And-SaveArticles([string]$RawJson) {
    if ([string]::IsNullOrWhiteSpace($RawJson)) {
        throw "Boş JSON verisi kaydedilemez."
    }

    try {
        $parsed = $RawJson | ConvertFrom-Json
    }
    catch {
        throw "Geçersiz JSON biçimi: $($_.Exception.Message)"
    }

    if ($null -eq $parsed -or $null -eq $parsed.PSObject.Properties["articles"]) {
        throw "JSON içinde 'articles' dizisi bulunmalıdır."
    }

    $articleCount = 0
    if ($null -ne $parsed.articles) {
        $articleCount = @($parsed.articles).Count
    }

    $normalized = $RawJson.Replace("`r`n", "`n").TrimEnd() + "`n"
    Write-Utf8Text -Path $ContentArticlesPath -Text $normalized
    Write-Utf8Text -Path $RootArticlesPath -Text $normalized

    return $articleCount
}

function Invoke-GitInRepo([string[]]$Arguments) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "git"
    $psi.WorkingDirectory = $ProjectRoot
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $escaped = $Arguments | ForEach-Object {
        if ($_ -match '[\s"]') {
            '"' + ($_.Replace('"', '\"')) + '"'
        } else {
            $_
        }
    }
    $psi.Arguments = ($escaped -join ' ')

    $proc = [System.Diagnostics.Process]::Start($psi)
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()

    return @{
        ExitCode = $proc.ExitCode
        StdOut   = $stdout.Trim()
        StdErr   = $stderr.Trim()
    }
}

function Get-RepoStatus {
    $branchRes = Invoke-GitInRepo @("rev-parse", "--abbrev-ref", "HEAD")
    $remoteRes = Invoke-GitInRepo @("remote", "get-url", "origin")
    $diffRes = Invoke-GitInRepo @("status", "--porcelain", "--", "content/articles.json", "articles.json", "content/audio", "audio", "content/images", "images")

    return @{
        ok                = $true
        branch            = if ($branchRes.ExitCode -eq 0) { $branchRes.StdOut } else { "main" }
        remoteUrl         = if ($remoteRes.ExitCode -eq 0) { $remoteRes.StdOut } else { "" }
        hasPendingPublish = -not [string]::IsNullOrWhiteSpace($diffRes.StdOut)
        contentPath       = $ContentArticlesPath
    }
}

function Publish-ArticlesToWorker([string]$RawJson) {
    $cfg = Get-AdminConfig
    if ([string]::IsNullOrWhiteSpace($cfg.adminSecret) -or [string]::IsNullOrWhiteSpace($cfg.workerUrl)) {
        return @{
            synced  = $false
            skipped = $true
            message = "ADMIN_SECRET kayıtlı değil (yalnızca GitHub'a yayınlandı)."
        }
    }

    try {
        $fwd = Forward-WorkerAdminRequest -RemotePath "/admin/articles" -HttpMethod "POST" -BodyText $RawJson
        if ($fwd.StatusCode -ge 200 -and $fwd.StatusCode -lt 300) {
            Write-Host "[Worker D1] Makaleler aninda yayinlandi!" -ForegroundColor Green
            return @{
                synced  = $true
                skipped = $false
                message = "Cloudflare D1'e anında yayınlandı!"
            }
        }
        Write-Host "[Worker D1] Uyari (HTTP $($fwd.StatusCode)): $($fwd.Body)" -ForegroundColor Yellow
        return @{
            synced  = $false
            skipped = $false
            message = "Worker D1 yanıtı (HTTP $($fwd.StatusCode))"
        }
    }
    catch {
        Write-Host "[Worker D1] Hata: $($_.Exception.Message)" -ForegroundColor Yellow
        return @{
            synced  = $false
            skipped = $false
            message = $_.Exception.Message
        }
    }
}

function Publish-ArticlesToGitHub([int]$ArticleCount) {
    $pathsToStage = @("content/articles.json", "articles.json")
    if (Test-Path $ContentAudioDir) { $pathsToStage += "content/audio" }
    if (Test-Path $RootAudioDir) { $pathsToStage += "audio" }
    if (Test-Path $ContentImagesDir) { $pathsToStage += "content/images" }
    if (Test-Path $RootImagesDir) { $pathsToStage += "images" }

    $addArgs = @("add", "--") + $pathsToStage
    $addRes = Invoke-GitInRepo $addArgs
    if ($addRes.ExitCode -ne 0) {
        throw "git add başarısız: $($addRes.StdErr)"
    }

    $stagedArgs = @("diff", "--cached", "--name-only", "--") + $pathsToStage
    $stagedRes = Invoke-GitInRepo $stagedArgs
    $hasStagedChanges = -not [string]::IsNullOrWhiteSpace($stagedRes.StdOut)

    if ($hasStagedChanges) {
        $commitMsg = "Update articles and audio ($ArticleCount makale)"
        $commitArgs = @("commit", "-m", $commitMsg, "--") + $pathsToStage
        $commitRes = Invoke-GitInRepo $commitArgs
        if ($commitRes.ExitCode -ne 0) {
            throw "git commit başarısız: $($commitRes.StdErr) $($commitRes.StdOut)"
        }
    } else {
        $aheadRes = Invoke-GitInRepo @("rev-list", "--count", "origin/main..HEAD")
        $aheadCount = 0
        [int]::TryParse($aheadRes.StdOut.Trim(), [ref]$aheadCount) | Out-Null
        if ($aheadCount -le 0) {
            return @{
                ok           = $true
                published    = $false
                articleCount = $ArticleCount
                message      = "Değişiklik yok; tüm makaleler ve ses dosyaları zaten yayında."
            }
        }
    }

    $pushRes = Invoke-GitInRepo @("push", "origin", "main")
    if ($pushRes.ExitCode -ne 0) {
        Write-Host "[Git] Ilk push reddedildi, origin/main ile esitlenip tekrar deneniyor..." -ForegroundColor Yellow
        $pullRes = Invoke-GitInRepo @("pull", "--rebase", "--autostash", "-X", "ours", "origin", "main")
        if ($pullRes.ExitCode -eq 0) {
            $pushRes = Invoke-GitInRepo @("push", "origin", "main")
        } else {
            Write-Host "[Git Pull Hata] $($pullRes.StdErr)" -ForegroundColor Red
        }
    }
    if ($pushRes.ExitCode -ne 0) {
        Write-Host "[Git Push Hata] $($pushRes.StdErr)" -ForegroundColor Red
        throw "Yerel olarak kaydedildi ancak GitHub'a gönderilemedi (internet veya kimlik doğrulama kontrol edin): $($pushRes.StdErr)"
    }

    $shaRes = Invoke-GitInRepo @("rev-parse", "--short", "HEAD")
    $commitHash = if ($shaRes.ExitCode -eq 0) { $shaRes.StdOut } else { "" }

    return @{
        ok           = $true
        published    = $true
        commit       = $commitHash
        articleCount = $ArticleCount
        message      = "GitHub'a yayınlandı ($commitHash)! Makaleler ve podcast sesleri kısa sürede aktif olacak."
    }
}

function Get-AdminConfig {
    $workerUrl = $DefaultWorkerUrl
    $adminSecret = ""
    $geminiApiKey = ""
    $geminiModel = "gemini-2.5-flash-lite"
    if (Test-Path $AdminConfigPath) {
        try {
            $parsed = (Read-Utf8Text $AdminConfigPath) | ConvertFrom-Json
            if ($parsed.workerUrl) { $workerUrl = [string]$parsed.workerUrl }
            if ($parsed.adminSecret) { $adminSecret = [string]$parsed.adminSecret }
            if ($parsed.geminiApiKey) { $geminiApiKey = [string]$parsed.geminiApiKey }
            if ($parsed.geminiModel) { $geminiModel = [string]$parsed.geminiModel }
        }
        catch {}
    }
    return @{
        workerUrl    = $workerUrl.Trim().TrimEnd("/")
        adminSecret  = $adminSecret.Trim()
        geminiApiKey = $geminiApiKey.Trim()
        geminiModel  = if ([string]::IsNullOrWhiteSpace($geminiModel)) { "gemini-2.5-flash-lite" } else { $geminiModel.Trim() }
    }
}

function Write-LocalAdminConfig([hashtable]$Cfg) {
    $obj = [ordered]@{
        workerUrl    = $Cfg.workerUrl
        adminSecret  = $Cfg.adminSecret
        geminiApiKey = $Cfg.geminiApiKey
        geminiModel  = $Cfg.geminiModel
    }
    Write-Utf8Text -Path $AdminConfigPath -Text (($obj | ConvertTo-Json -Depth 3) + "`n")
}

function Save-AdminConfig([string]$RawJson) {
    $parsed = $RawJson | ConvertFrom-Json
    $current = Get-AdminConfig
    $nextUrl = if ($parsed.workerUrl) { ([string]$parsed.workerUrl).Trim().TrimEnd("/") } else { $current.workerUrl }
    $nextSecret = if ($null -ne $parsed.PSObject.Properties["adminSecret"] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.adminSecret)) {
        ([string]$parsed.adminSecret).Trim()
    } else {
        $current.adminSecret
    }

    $current.workerUrl = $nextUrl
    $current.adminSecret = $nextSecret
    Write-LocalAdminConfig $current

    return @{
        ok        = $true
        workerUrl = $nextUrl
        hasSecret = -not [string]::IsNullOrWhiteSpace($nextSecret)
        message   = "Yönetici bağlantısı yerel olarak kaydedildi."
    }
}

function Save-AiConfig([string]$RawJson) {
    $parsed = $RawJson | ConvertFrom-Json
    $current = Get-AdminConfig
    if ($null -ne $parsed.PSObject.Properties["geminiApiKey"] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.geminiApiKey)) {
        $current.geminiApiKey = ([string]$parsed.geminiApiKey).Trim()
    }
    if ($null -ne $parsed.PSObject.Properties["geminiModel"] -and -not [string]::IsNullOrWhiteSpace([string]$parsed.geminiModel)) {
        $current.geminiModel = ([string]$parsed.geminiModel).Trim()
    }
    Write-LocalAdminConfig $current

    return @{
        ok           = $true
        hasGeminiKey = -not [string]::IsNullOrWhiteSpace($current.geminiApiKey)
        geminiModel  = $current.geminiModel
        message      = "Gemini API ayarı yerel olarak kaydedildi."
    }
}

function Invoke-GeminiGenerateArticle([string]$RawJson) {
    $cfg = Get-AdminConfig
    if ([string]::IsNullOrWhiteSpace($cfg.geminiApiKey)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; needsKey = $true; message = "Önce Gemini API anahtarınızı girip kaydedin." } | ConvertTo-Json -Compress)
        }
    }

    $reqData = @{}
    if (-not [string]::IsNullOrWhiteSpace($RawJson)) {
        $reqData = $RawJson | ConvertFrom-Json
    }

    $level = "B1"
    if ($null -ne $reqData -and $null -ne $reqData.PSObject.Properties["level"] -and -not [string]::IsNullOrWhiteSpace([string]$reqData.level)) {
        $candidateLvl = ([string]$reqData.level).Trim().ToUpperInvariant()
        if ($candidateLvl -in @("A1", "A2", "B1", "B2", "C1", "C2")) {
            $level = $candidateLvl
        }
    }

    $topic = ""
    if ($null -ne $reqData -and $null -ne $reqData.PSObject.Properties["topic"]) {
        $topic = ([string]$reqData.topic).Trim()
    }

    $targetWords = 350
    if ($null -ne $reqData -and $null -ne $reqData.PSObject.Properties["wordCount"] -and $null -ne $reqData.wordCount) {
        $parsedWc = 0
        if ([int]::TryParse([string]$reqData.wordCount, [ref]$parsedWc)) {
            $targetWords = [math]::Max(100, [math]::Min(1500, $parsedWc))
        }
    }
    $minWords = [math]::Max(90, [int][math]::Round($targetWords * 0.90))
    $maxWords = [int][math]::Round($targetWords * 1.12)
    $paraGuide = if ($targetWords -lt 200) {
        "3 well-structured paragraphs"
    } elseif ($targetWords -le 420) {
        "4 to 5 well-structured paragraphs"
    } elseif ($targetWords -le 700) {
        "5 to 6 well-structured paragraphs"
    } else {
        "6 to 8 well-structured paragraphs"
    }
    $vocabMin = [math]::Max(20, [math]::Min(45, [int][math]::Round($targetWords * 0.09)))
    $vocabMax = [math]::Max(30, [math]::Min(65, [int][math]::Round($targetWords * 0.13)))

    $avoidTitles = @()
    if ($null -ne $reqData -and $null -ne $reqData.PSObject.Properties["existingTitles"] -and $null -ne $reqData.existingTitles) {
        $avoidTitles = @($reqData.existingTitles | Select-Object -First 40)
    }

    $levelGuides = @{
        "A1" = "CEFR A1 (Beginner): Very simple short sentences, high-frequency everyday vocabulary, present simple / past simple tenses, clear and easy to follow."
        "A2" = "CEFR A2 (Elementary): Straightforward connected sentences, everyday topics, basic linking words (because, however, when), practical vocabulary."
        "B1" = "CEFR B1 (Intermediate): Natural engaging prose, clear paragraph flow, moderate idiomatic expressions, varied tenses and everyday-to-general vocabulary."
        "B2" = "CEFR B2 (Upper Intermediate): Well-developed arguments and vivid details, richer collocations, nuanced transitions, articulate journalistic/essay style."
        "C1" = "CEFR C1 (Advanced): Sophisticated vocabulary, complex sentence structures, subtle ideas, compelling magazine-quality essay prose."
        "C2" = "CEFR C2 (Proficiency): Literary or scholarly elegance, precise idioms, rich stylistic variety, deep intellectual engagement."
    }

    $randomSeedDomains = @(
        "everyday science & surprising natural phenomena",
        "human psychology & habits",
        "world history & forgotten stories",
        "architecture & urban design",
        "food culture & culinary traditions",
        "technology & the future of work",
        "music, art & creative thinking",
        "travel, geography & hidden places",
        "oceans, wildlife & ecosystems",
        "space exploration & astronomy",
        "language, communication & memory",
        "sports, endurance & human performance",
        "economics, trade & how everyday objects are made",
        "sleep, health & modern lifestyle"
    )
    $suggestedDomain = $randomSeedDomains[(Get-Random -Minimum 0 -Maximum $randomSeedDomains.Count)]

    $topicInstruction = if (-not [string]::IsNullOrWhiteSpace($topic)) {
        "Write specifically about this topic: `"$topic`"."
    } else {
        "Choose an original, fascinating, specific angle within or inspired by: $suggestedDomain (pick a fresh, concrete topic—not generic)."
    }

    $avoidBlock = if ($avoidTitles.Count -gt 0) {
        "Do NOT repeat or closely imitate any of these existing article titles: " + ($avoidTitles -join "; ") + "."
    } else {
        ""
    }

    $prompt = @"
You are a senior English reading editor for the Line Reader language-learning app.
Create ONE original English reading article and return ONLY a valid JSON object matching this exact schema:
{
  "title": "Engaging English title (4-9 words)",
  "description": "Rich, engaging English summary for the article card (strictly 2 full sentences, 32 to 48 words). Must hook the reader and clearly preview what the article explores—never a single short sentence.",
  "category": "Single clear English category (e.g. Science, History, Culture, Psychology, Technology, Nature, Travel, Society, Health, Daily Life)",
  "content": "Full English article text with $paraGuide separated by double newlines (\n\n). MANDATORY target length: approximately $targetWords words (strictly between $minWords and $maxWords words — NEVER write fewer than $minWords words).",
  "word_meanings": {
    "example_word": "contextual Turkish meaning (concise, 1-5 Turkish words)"
  },
  "word_relations": {
    "example_word": {
      "syn": ["contextual English synonym 1", "contextual English synonym 2"],
      "ant": ["contextual English antonym 1"]
    }
  },
  "paragraph_translations": [
    "Natural, fluent Turkish translation of paragraph 1.",
    "Natural, fluent Turkish translation of paragraph 2."
  ],
  "sentence_translations": {
    "Exact English sentence from content.": "Natural contextual Turkish translation of that exact sentence."
  }
}

Strict requirements:
1. Level: $($levelGuides[$level])
2. Topic: $topicInstruction
3. $avoidBlock
4. Title, description, category, and content MUST all be in natural, well-edited English. "description" MUST be strictly 2 complete, engaging sentences totaling 32-48 words (never a short 10-word fragment).
5. CRITICAL WORD COUNT RULE: The word count of "content" MUST be close to $targetWords words (strictly between $minWords and $maxWords words), split into $paraGuide separated by \n\n. Do NOT summarize or cut it short, and do NOT include the title inside "content".
6. "word_meanings" MUST contain $vocabMin to $vocabMax important English words or short phrases that ACTUALLY appear verbatim in "content", with lowercase keys and accurate, natural Turkish meanings suited to the exact context of the article (no English explanations, just concise Turkish equivalents).
7. "word_relations" MUST cover the same key words from "word_meanings" with lowercase keys. For each word, provide 2 to 3 natural English synonyms ("syn") and 1 to 2 natural English antonyms ("ant") that STRICTLY match the exact sense/meaning of the word inside THIS article's sentence context (never unrelated dictionary senses; use an empty array [] for "ant" only when a concrete noun has no natural opposite).
8. "paragraph_translations" MUST be a JSON array with the exact same number of elements as the paragraphs in "content", providing fluent Turkish translations in order.
9. "sentence_translations" MUST map every sentence of "content" (verbatim English sentence as key) to its fluent, contextual Turkish translation.
10. Output raw JSON only—no markdown fences, no commentary.
"@

    $requestObjNoThink = @{
        contents = @(
            @{
                role  = "user"
                parts = @(
                    @{ text = $prompt }
                )
            }
        )
        generationConfig = @{
            temperature      = 0.85
            maxOutputTokens  = 8192
            responseMimeType = "application/json"
            thinkingConfig   = @{
                thinkingBudget = 0
            }
        }
    }
    $requestBodyNoThink = $requestObjNoThink | ConvertTo-Json -Depth 8 -Compress

    $requestObjStandard = @{
        contents = @(
            @{
                role  = "user"
                parts = @(
                    @{ text = $prompt }
                )
            }
        )
        generationConfig = @{
            temperature      = 0.85
            maxOutputTokens  = 8192
            responseMimeType = "application/json"
        }
    }
    $requestBodyStandard = $requestObjStandard | ConvertTo-Json -Depth 8 -Compress

    # Ekstra /models ön sorgusu kaldırıldı: güncel aktif Gemini modelleri (2.0/2.5 404 döndürüyor)
    $preferredModels = @("gemini-flash-latest", "gemini-3-flash-preview")
    if (-not [string]::IsNullOrWhiteSpace($cfg.geminiModel) -and $cfg.geminiModel -notlike "*2.5*" -and $cfg.geminiModel -notlike "*2.0*") {
        $preferredModels = @($cfg.geminiModel) + $preferredModels
    }
    $modelsToTry = @($preferredModels | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

    $lastErrorMsg = "Gemini API yanıt vermedi."
    $lastStatus = 502
    $hadTransientOverload = $false

    # Geçici 503 yoğunluklarında hızlıca Cloudflare AI yedeğine düşmek için tek tur dene
    for ($attemptPass = 1; $attemptPass -le 1; $attemptPass++) {
        $passModels = $modelsToTry

        $abortAll = $false
        foreach ($modelName in $passModels) {
            Write-Host "[Gemini] Deneniyor: $modelName ..." -ForegroundColor DarkCyan
            $endpoint = "https://generativelanguage.googleapis.com/v1beta/models/${modelName}:generateContent?key=$([System.Uri]::EscapeDataString($cfg.geminiApiKey))"
            $webReq = [System.Net.HttpWebRequest]::Create($endpoint)
            $webReq.Method = "POST"
            $webReq.Timeout = 18000
            $webReq.Accept = "application/json"
            $webReq.ContentType = "application/json; charset=utf-8"

            $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($requestBodyStandard)
            $webReq.ContentLength = $bodyBytes.Length
            $reqStream = $webReq.GetRequestStream()
            try {
                $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
            }
            finally {
                $reqStream.Dispose()
            }

            try {
                $webRes = $webReq.GetResponse()
                $reader = New-Object System.IO.StreamReader($webRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try {
                    $resText = $reader.ReadToEnd()
                }
                finally {
                    $reader.Dispose()
                    $webRes.Close()
                }

                $parsedRes = $resText | ConvertFrom-Json
                $rawModelText = ""
                if ($null -ne $parsedRes.candidates -and $parsedRes.candidates.Count -gt 0) {
                    $parts = $parsedRes.candidates[0].content.parts
                    if ($null -ne $parts -and $parts.Count -gt 0) {
                        $rawModelText = [string]$parts[0].text
                    }
                }

                if ([string]::IsNullOrWhiteSpace($rawModelText)) {
                    $lastErrorMsg = "Gemini boş yanıt döndürdü ($modelName)."
                    continue
                }

                $cleanedJson = $rawModelText.Trim()
                if ($cleanedJson -match '(?s)^```(?:json)?\s*(.*?)\s*```$') {
                    $cleanedJson = $Matches[1].Trim()
                }
                $firstBrace = $cleanedJson.IndexOf('{')
                $lastBrace = $cleanedJson.LastIndexOf('}')
                if ($firstBrace -ge 0 -and $lastBrace -gt $firstBrace) {
                    $cleanedJson = $cleanedJson.Substring($firstBrace, $lastBrace - $firstBrace + 1)
                }

                $articleObj = $cleanedJson | ConvertFrom-Json
                $genTitle = if ($articleObj.title) { ([string]$articleObj.title).Trim() } else { "" }
                $genDesc = if ($articleObj.description) { ([string]$articleObj.description).Trim() } else { "" }
                $genCat = if ($articleObj.category) { ([string]$articleObj.category).Trim() } else { "General" }
                $genContent = if ($articleObj.content) { ([string]$articleObj.content).Replace("`r`n", "`n").Trim() } else { "" }

                if ([string]::IsNullOrWhiteSpace($genTitle) -or [string]::IsNullOrWhiteSpace($genContent)) {
                    $lastErrorMsg = "Gemini çıktısında başlık veya içerik eksikti ($modelName)."
                    continue
                }

                $actualWordCount = @($genContent -split '\s+' | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }).Count
                $minAcceptableWords = [int][math]::Round($targetWords * 0.85)
                if ($actualWordCount -lt $minAcceptableWords) {
                    Write-Host "[Gemini] $modelName hedef kelime sayisinin altinda kaldi ($actualWordCount / $targetWords kelime); sonraki model deneniyor..." -ForegroundColor Yellow
                    $lastErrorMsg = "Makale hedef uzunluktan kısa geldi ($actualWordCount / $targetWords kelime)."
                    continue
                }

                $wmOrdered = [ordered]@{}
                if ($null -ne $articleObj.PSObject.Properties["word_meanings"] -and $null -ne $articleObj.word_meanings) {
                    foreach ($prop in $articleObj.word_meanings.PSObject.Properties) {
                        $k = ([string]$prop.Name).Trim().ToLowerInvariant()
                        $v = ([string]$prop.Value).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($k) -and -not [string]::IsNullOrWhiteSpace($v)) {
                            $wmOrdered[$k] = $v
                        }
                    }
                }

                $wrOrdered = [ordered]@{}
                if ($null -ne $articleObj.PSObject.Properties["word_relations"] -and $null -ne $articleObj.word_relations) {
                    foreach ($prop in $articleObj.word_relations.PSObject.Properties) {
                        $rk = ([string]$prop.Name).Trim().ToLowerInvariant()
                        $rv = $prop.Value
                        if ([string]::IsNullOrWhiteSpace($rk) -or $null -eq $rv) { continue }
                        $synArr = New-Object System.Collections.ArrayList
                        $antArr = New-Object System.Collections.ArrayList
                        $rawSyn = if ($null -ne $rv.PSObject.Properties["syn"]) { $rv.syn } elseif ($null -ne $rv.PSObject.Properties["synonyms"]) { $rv.synonyms } else { @() }
                        $rawAnt = if ($null -ne $rv.PSObject.Properties["ant"]) { $rv.ant } elseif ($null -ne $rv.PSObject.Properties["antonyms"]) { $rv.antonyms } else { @() }
                        foreach ($item in @($rawSyn)) {
                            $clean = ([string]$item).Trim().ToLowerInvariant()
                            if (-not [string]::IsNullOrWhiteSpace($clean) -and $clean -ne $rk -and -not $synArr.Contains($clean)) {
                                [void]$synArr.Add($clean)
                                if ($synArr.Count -ge 5) { break }
                            }
                        }
                        foreach ($item in @($rawAnt)) {
                            $clean = ([string]$item).Trim().ToLowerInvariant()
                            if (-not [string]::IsNullOrWhiteSpace($clean) -and $clean -ne $rk -and -not $antArr.Contains($clean)) {
                                [void]$antArr.Add($clean)
                                if ($antArr.Count -ge 4) { break }
                            }
                        }
                        if ($synArr.Count -gt 0 -or $antArr.Count -gt 0) {
                            $entryObj = [ordered]@{}
                            if ($synArr.Count -gt 0) { $entryObj["syn"] = @($synArr) }
                            if ($antArr.Count -gt 0) { $entryObj["ant"] = @($antArr) }
                            $wrOrdered[$rk] = $entryObj
                        }
                    }
                }

                $paraTrList = New-Object System.Collections.ArrayList
                if ($null -ne $articleObj.PSObject.Properties["paragraph_translations"] -and $null -ne $articleObj.paragraph_translations) {
                    foreach ($pt in @($articleObj.paragraph_translations)) {
                        $cleanPt = ([string]$pt).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($cleanPt)) {
                            [void]$paraTrList.Add($cleanPt)
                        }
                    }
                }

                $sentTrOrdered = [ordered]@{}
                if ($null -ne $articleObj.PSObject.Properties["sentence_translations"] -and $null -ne $articleObj.sentence_translations) {
                    foreach ($prop in $articleObj.sentence_translations.PSObject.Properties) {
                        $sk = ([string]$prop.Name).Trim()
                        $sv = ([string]$prop.Value).Trim()
                        if (-not [string]::IsNullOrWhiteSpace($sk) -and -not [string]::IsNullOrWhiteSpace($sv)) {
                            $sentTrOrdered[$sk] = $sv
                        }
                    }
                }

                Write-Host "[Gemini] Basarili: $modelName -> $genTitle" -ForegroundColor Green
                $payload = @{
                    ok      = $true
                    model   = $modelName
                    article = @{
                        level                  = $level
                        title                  = $genTitle
                        description            = $genDesc
                        category               = $genCat
                        author                 = "Line Reader"
                        language               = "en"
                        content                = $genContent
                        word_meanings          = $wmOrdered
                        word_relations         = $wrOrdered
                        paragraph_translations = @($paraTrList)
                        sentence_translations  = $sentTrOrdered
                    }
                }
                return @{
                    StatusCode = 200
                    Body       = ($payload | ConvertTo-Json -Depth 8 -Compress)
                }
            }
            catch [System.Net.WebException] {
                $errRes = $_.Exception.Response
                if ($null -ne $errRes) {
                    $code = [int]$errRes.StatusCode
                    $lastStatus = $code
                    if ($code -eq 503 -or $code -eq 429 -or $code -eq 500) {
                        $hadTransientOverload = $true
                    }
                    $reader = New-Object System.IO.StreamReader($errRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
                    try {
                        $errBody = $reader.ReadToEnd()
                    }
                    finally {
                        $reader.Dispose()
                        $errRes.Close()
                    }
                    try {
                        $errJson = $errBody | ConvertFrom-Json
                        if ($errJson.error -and $errJson.error.message) {
                            $lastErrorMsg = "Gemini hatası ($modelName / HTTP $code): $($errJson.error.message)"
                        } else {
                            $lastErrorMsg = "Gemini hatası ($modelName / HTTP $code)."
                        }
                    }
                    catch {
                        $lastErrorMsg = "Gemini hatası ($modelName / HTTP $code)."
                    }
                    Write-Host "[Gemini] $modelName -> HTTP $code" -ForegroundColor Yellow

                    # API key geçersizse diğer modelleri denemeye gerek yok
                    if ($code -eq 400 -or $code -eq 401 -or $code -eq 403) {
                        $abortAll = $true
                        break
                    }
                } else {
                    $lastStatus = 502
                    $lastErrorMsg = "Gemini sunucusuna bağlanılamadı: $($_.Exception.Message)"
                    $abortAll = $true
                    break
                }
            }
            catch {
                $lastStatus = 500
                $lastErrorMsg = "Gemini çıktısı işlenemedi ($modelName): $($_.Exception.Message)"
            }
        }
        if ($abortAll) { break }
    }

    # 3. Katman Yedek: Google Gemini yoğun/503 ise Cloudflare Workers AI (Llama 3.3 70B) üzerinden üret!
    if (-not [string]::IsNullOrWhiteSpace($cfg.workerUrl) -and -not [string]::IsNullOrWhiteSpace($cfg.adminSecret)) {
        try {
            Write-Host "[Cloudflare AI] Gemini yanit vermedi; Llama 3.3 70B yedegi deneniyor ($targetWords kelime)..." -ForegroundColor Cyan
            $wfBody = (@{ level = $level; topic = $topic; wordCount = $targetWords } | ConvertTo-Json -Compress)
            $wfUrl = "$($cfg.workerUrl.TrimEnd('/'))/admin/generate-article"
            $wfReq = [System.Net.HttpWebRequest]::Create($wfUrl)
            $wfReq.Method = "POST"
            $wfReq.Timeout = 60000
            $wfReq.Accept = "application/json"
            $wfReq.ContentType = "application/json; charset=utf-8"
            $wfReq.Headers.Add("X-Admin-Secret", $cfg.adminSecret)
            $wfBytes = [System.Text.Encoding]::UTF8.GetBytes($wfBody)
            $wfReq.ContentLength = $wfBytes.Length
            $wfStream = $wfReq.GetRequestStream()
            try { $wfStream.Write($wfBytes, 0, $wfBytes.Length) } finally { $wfStream.Dispose() }
            $wfRes = $wfReq.GetResponse()
            $wfReader = New-Object System.IO.StreamReader($wfRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try { $wfText = $wfReader.ReadToEnd() } finally { $wfReader.Dispose(); $wfRes.Close() }
            $wfJson = $wfText | ConvertFrom-Json
            if ($wfJson.ok -and $null -ne $wfJson.article) {
                Write-Host "[Cloudflare AI] Makale hazir ($($wfJson.model)): $($wfJson.article.title)" -ForegroundColor Green
                return @{
                    StatusCode = 200
                    Body       = (@{ ok = $true; model = [string]$wfJson.model; article = $wfJson.article } | ConvertTo-Json -Depth 10 -Compress)
                }
            }
        }
        catch {
            Write-Host "[Cloudflare AI] Yedek uretim hatasi: $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    if ($lastStatus -eq 503) {
        $lastErrorMsg = "Google Gemini sunucuları şu an geçici olarak çok yoğun (HTTP 503). Cloudflare Worker güncelleyip (Deploy) tekrar deneyin — otomatik Llama 3.3 70B yedeği devreye girecektir."
    }

    return @{
        StatusCode = $lastStatus
        Body       = (@{ ok = $false; message = $lastErrorMsg } | ConvertTo-Json -Compress)
    }
}

function Convert-PcmToWavBytes([byte[]]$PcmBytes, [int]$SampleRate = 24000) {
    $ms = New-Object System.IO.MemoryStream
    $bw = New-Object System.IO.BinaryWriter($ms)
    try {
        $pcmLen = $PcmBytes.Length
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("RIFF"))
        $bw.Write([int](36 + $pcmLen))
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("WAVE"))
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("fmt "))
        $bw.Write([int]16)
        $bw.Write([int16]1)
        $bw.Write([int16]1)
        $bw.Write([int]$SampleRate)
        $bw.Write([int]($SampleRate * 2))
        $bw.Write([int16]2)
        $bw.Write([int16]16)
        $bw.Write([System.Text.Encoding]::ASCII.GetBytes("data"))
        $bw.Write([int]$pcmLen)
        $bw.Write($PcmBytes)
        $bw.Flush()
        return $ms.ToArray()
    }
    finally {
        $bw.Dispose()
        $ms.Dispose()
    }
}

function Convert-WavBytesToM4aBytes([byte[]]$WavBytes) {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    })[0]
    $asTaskProgress = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncActionWithProgress`1'
    })[0]

    $null = [Windows.Storage.Streams.InMemoryRandomAccessStream, Windows.Storage.Streams, ContentType=WindowsRuntime]
    $null = [Windows.Media.Transcoding.MediaTranscoder, Windows.Media.Transcoding, ContentType=WindowsRuntime]
    $null = [Windows.Media.MediaProperties.MediaEncodingProfile, Windows.Media.MediaProperties, ContentType=WindowsRuntime]
    $null = [Windows.Media.MediaProperties.AudioEncodingQuality, Windows.Media.MediaProperties, ContentType=WindowsRuntime]

    $src = New-Object Windows.Storage.Streams.InMemoryRandomAccessStream
    $dst = New-Object Windows.Storage.Streams.InMemoryRandomAccessStream
    try {
        $netSrc = [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForWrite($src)
        $netSrc.Write($WavBytes, 0, $WavBytes.Length)
        $netSrc.Flush()
        $src.Seek(0)

        $profile = [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateM4a([Windows.Media.MediaProperties.AudioEncodingQuality]::High)
        $transcoder = New-Object Windows.Media.Transcoding.MediaTranscoder
        $prepTask = $asTaskGeneric.MakeGenericMethod([Windows.Media.Transcoding.PrepareTranscodeResult]).Invoke($null, @($transcoder.PrepareStreamTranscodeAsync($src, $dst, $profile)))
        $prepTask.Wait() | Out-Null
        $prep = $prepTask.Result
        if (-not $prep.CanTranscode) {
            throw "Windows AAC kodlayıcı başlatılamadı ($($prep.FailureReason))."
        }

        $runTask = $asTaskProgress.MakeGenericMethod([double]).Invoke($null, @($prep.TranscodeAsync()))
        $runTask.Wait() | Out-Null

        $dst.Seek(0)
        $netDst = [System.IO.WindowsRuntimeStreamExtensions]::AsStreamForRead($dst)
        $outMs = New-Object System.IO.MemoryStream
        try {
            $netDst.CopyTo($outMs)
            return $outMs.ToArray()
        }
        finally {
            $outMs.Dispose()
            $netDst.Dispose()
        }
    }
    finally {
        $src.Dispose()
        $dst.Dispose()
    }
}

function Split-ContentIntoSentencesForAudio([string]$Content) {
    $norm = ($Content -replace "`r`n", "`n").Trim()
    if ([string]::IsNullOrWhiteSpace($norm)) { return @() }
    $paragraphs = if ($norm.Contains("`n`n")) {
        [regex]::Split($norm, '\n\s*\n+')
    } else {
        $norm.Split("`n")
    }
    $paragraphs = @($paragraphs | ForEach-Object { $_.Trim() } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })

    $abbrevs = @("mr", "mrs", "ms", "dr", "prof", "sr", "jr", "st", "vs", "etc", "e.g", "i.e", "u.s", "u.k")
    $sentences = New-Object System.Collections.ArrayList
    $globalIdx = 0

    for ($pIdx = 0; $pIdx -lt $paragraphs.Count; $pIdx++) {
        $para = $paragraphs[$pIdx]
        $segStart = 0
        $i = 0
        while ($i -lt $para.Length) {
            $ch = $para[$i]
            if ($ch -eq '.' -or $ch -eq '!' -or $ch -eq '?') {
                $skipDot = $false
                if ($ch -eq '.') {
                    if ($i -gt 0 -and ($i + 1) -lt $para.Length -and [char]::IsDigit($para[$i - 1]) -and [char]::IsDigit($para[$i + 1])) {
                        $skipDot = $true
                    } else {
                        $tokStart = $i - 1
                        while ($tokStart -ge 0 -and -not [char]::IsWhiteSpace($para[$tokStart]) -and $para[$tokStart] -ne '(' -and $para[$tokStart] -ne '"') {
                            $tokStart--
                        }
                        $tok = $para.Substring($tokStart + 1, $i - ($tokStart + 1)).ToLowerInvariant()
                        if ($abbrevs -contains $tok -or ($tok.Length -eq 1 -and $tok -match '^[a-z]$')) {
                            $skipDot = $true
                        }
                    }
                }
                if ($skipDot) { $i++; continue }

                $end = $i + 1
                $closingChars = @([char]'.', [char]'!', [char]'?', [char]'"', [char]"'", [char]')', [char]0x201D, [char]0x2019)
                while ($end -lt $para.Length -and ($closingChars -contains $para[$end])) {
                    $end++
                }
                if ($end -ge $para.Length -or [char]::IsWhiteSpace($para[$end])) {
                    $piece = $para.Substring($segStart, $end - $segStart).Trim()
                    if (-not [string]::IsNullOrWhiteSpace($piece)) {
                        [void]$sentences.Add(@{ p = $pIdx; s = $globalIdx; text = $piece })
                        $globalIdx++
                    }
                    $segStart = $end
                    $i = $end
                    continue
                }
            }
            $i++
        }
        if ($segStart -lt $para.Length) {
            $piece = $para.Substring($segStart).Trim()
            if (-not [string]::IsNullOrWhiteSpace($piece)) {
                [void]$sentences.Add(@{ p = $pIdx; s = $globalIdx; text = $piece })
                $globalIdx++
            }
        }
    }
    return @($sentences)
}

function Compute-AudioSentenceSegments([string]$Content, [byte[]]$PcmBytes, [int]$SampleRate = 24000) {
    $sentences = Split-ContentIntoSentencesForAudio $Content
    if ($sentences.Count -eq 0 -or $PcmBytes.Length -lt 480) { return @() }

    $totalSamples = [math]::Floor($PcmBytes.Length / 2)
    $totalMs = [int][math]::Round(($totalSamples * 1000.0) / $SampleRate)
    if ($totalMs -le 0) { return @() }

    # 20ms'lik enerji çerçeveleri oluşturup cümle sınırlarını en yakın duraklamaya oturt.
    $frameMs = 20
    $samplesPerFrame = [int](($SampleRate * $frameMs) / 1000)
    $frameCount = [math]::Floor($totalSamples / $samplesPerFrame)
    $energies = New-Object double[] $frameCount
    for ($f = 0; $f -lt $frameCount; $f++) {
        $baseByte = $f * $samplesPerFrame * 2
        $sum = 0.0
        for ($k = 0; $k -lt $samplesPerFrame; $k += 4) {
            $sample = [BitConverter]::ToInt16($PcmBytes, $baseByte + ($k * 2))
            $sum += [math]::Abs($sample)
        }
        $energies[$f] = $sum
    }

    $totalWeight = 0.0
    $weights = New-Object double[] $sentences.Count
    for ($i = 0; $i -lt $sentences.Count; $i++) {
        $w = [double]$sentences[$i].text.Length + 8.0
        if ($i -gt 0 -and $sentences[$i].p -ne $sentences[$i - 1].p) {
            $w += 14.0
        }
        $weights[$i] = $w
        $totalWeight += $w
    }

    $segments = New-Object System.Collections.ArrayList
    $accWeight = 0.0
    $prevEndMs = 0

    for ($i = 0; $i -lt $sentences.Count; $i++) {
        $startMs = $prevEndMs
        $accWeight += $weights[$i]
        $endMs = if ($i -eq ($sentences.Count - 1)) {
            $totalMs
        } else {
            $expectedMs = [int][math]::Round(($accWeight / $totalWeight) * $totalMs)
            $centerFrame = [int][math]::Floor($expectedMs / $frameMs)
            $winFrames = [int][math]::Floor(1300 / $frameMs)
            $minF = [math]::Max([int][math]::Floor(($startMs + 250) / $frameMs), $centerFrame - $winFrames)
            $maxF = [math]::Min($frameCount - 2, $centerFrame + $winFrames)
            $bestFrame = $centerFrame
            if ($maxF -gt $minF -and $minF -ge 0) {
                $bestScore = [double]::MaxValue
                for ($f = $minF; $f -le $maxF; $f++) {
                    $distPenalty = 1.0 + ([math]::Abs($f - $centerFrame) / [double]($winFrames + 1)) * 0.45
                    $score = ($energies[$f] + $energies[$f + 1]) * $distPenalty
                    if ($score -lt $bestScore) {
                        $bestScore = $score
                        $bestFrame = $f
                    }
                }
            }
            [math]::Max($startMs + 200, [math]::Min($totalMs - 100, $bestFrame * $frameMs))
        }

        [void]$segments.Add([ordered]@{
            p        = [int]$sentences[$i].p
            s        = [int]$sentences[$i].s
            start_ms = [int]$startMs
            end_ms   = [int]$endMs
        })
        $prevEndMs = $endMs
    }

    return @($segments)
}

function Convert-Mp3FileToM4aBytes([string]$Mp3Path) {
    $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Count -eq 1
    })[0]
    $asTaskProgress = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncActionWithProgress`1'
    })[0]

    $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType=WindowsRuntime]
    $null = [Windows.Media.Transcoding.MediaTranscoder, Windows.Media.Transcoding, ContentType=WindowsRuntime]
    $null = [Windows.Media.MediaProperties.MediaEncodingProfile, Windows.Media.MediaProperties, ContentType=WindowsRuntime]
    $null = [Windows.Media.MediaProperties.AudioEncodingQuality, Windows.Media.MediaProperties, ContentType=WindowsRuntime]

    $tempM4a = [System.IO.Path]::ChangeExtension($Mp3Path, ".m4a")
    try {
        [System.IO.File]::WriteAllBytes($tempM4a, [byte[]]@())
        $srcTask = $asTaskGeneric.MakeGenericMethod([Windows.Storage.StorageFile]).Invoke($null, @([Windows.Storage.StorageFile]::GetFileFromPathAsync($Mp3Path)))
        $srcTask.Wait() | Out-Null
        $srcFile = $srcTask.Result

        $dstTask = $asTaskGeneric.MakeGenericMethod([Windows.Storage.StorageFile]).Invoke($null, @([Windows.Storage.StorageFile]::GetFileFromPathAsync($tempM4a)))
        $dstTask.Wait() | Out-Null
        $dstFile = $dstTask.Result

        $profile = [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateM4a([Windows.Media.MediaProperties.AudioEncodingQuality]::High)
        $transcoder = New-Object Windows.Media.Transcoding.MediaTranscoder
        $prepTask = $asTaskGeneric.MakeGenericMethod([Windows.Media.Transcoding.PrepareTranscodeResult]).Invoke($null, @($transcoder.PrepareFileTranscodeAsync($srcFile, $dstFile, $profile)))
        $prepTask.Wait() | Out-Null
        $prep = $prepTask.Result
        if (-not $prep.CanTranscode) {
            throw "MP3 -> M4A donusumu baslatilamadi ($($prep.FailureReason))."
        }
        $runTask = $asTaskProgress.MakeGenericMethod([double]).Invoke($null, @($prep.TranscodeAsync()))
        $runTask.Wait() | Out-Null
        return [System.IO.File]::ReadAllBytes($tempM4a)
    }
    finally {
        if (Test-Path $tempM4a) { Remove-Item -Path $tempM4a -Force -ErrorAction SilentlyContinue }
    }
}

function Invoke-EdgeNeuralTtsAudio([string]$SafeId, [string]$EdgeVoice, [string]$Content) {
    $scriptPath = Join-Path $PSScriptRoot "edge_tts.mjs"
    if (-not (Test-Path $scriptPath)) {
        return @{ StatusCode = 500; Body = (@{ ok = $false; message = "edge_tts.mjs bulunamadı." } | ConvertTo-Json -Compress) }
    }

    $tmpDir = [System.IO.Path]::GetTempPath()
    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $inJson = Join-Path $tmpDir "lr_edge_${stamp}.json"
    $outMp3 = Join-Path $tmpDir "lr_edge_${stamp}.mp3"
    $outMeta = Join-Path $tmpDir "lr_edge_${stamp}.meta.json"

    try {
        $inPayload = (@{ text = $Content; voice = $EdgeVoice } | ConvertTo-Json -Compress)
        [System.IO.File]::WriteAllText($inJson, $inPayload, (New-Object System.Text.UTF8Encoding($false)))

        Write-Host "[Podcast Edge Neural] Ses uretiliyor: $EdgeVoice -> $SafeId ..." -ForegroundColor Cyan
        $nodeOut = & node $scriptPath $inJson $outMp3 $outMeta 2>&1
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $outMp3)) {
            $errText = ($nodeOut | Out-String).Trim()
            return @{ StatusCode = 502; Body = (@{ ok = $false; message = "Edge Neural TTS hatası: $errText" } | ConvertTo-Json -Compress) }
        }

        $m4aBytes = Convert-Mp3FileToM4aBytes -Mp3Path $outMp3

        $wordBoundaries = @()
        $durationMs = 0
        if (Test-Path $outMeta) {
            $metaObj = (Get-Content -Path $outMeta -Raw -Encoding UTF8) | ConvertFrom-Json
            if ($null -ne $metaObj.wordBoundaries) {
                $wordBoundaries = @($metaObj.wordBoundaries)
                if ($wordBoundaries.Count -gt 0) {
                    $lastWb = $wordBoundaries[$wordBoundaries.Count - 1]
                    $durationMs = [int]($lastWb.offsetMs + $lastWb.durationMs + 250)
                }
            }
        }
        if ($durationMs -le 0) {
            $mp3Len = (Get-Item $outMp3).Length
            $durationMs = [int][math]::Max(1000, [math]::Round(($mp3Len * 8.0) / 96.0))
        }

        $sentences = Split-ContentIntoSentencesForAudio $Content
        $segments = @()
        if ($sentences.Count -gt 0 -and $wordBoundaries.Count -gt 0) {
            $wbIdx = 0
            foreach ($s in $sentences) {
                $sWords = @([regex]::Matches($s, "[A-Za-z0-9']+"))
                if ($sWords.Count -eq 0 -or $wbIdx -ge $wordBoundaries.Count) { continue }
                $startMs = [int]$wordBoundaries[$wbIdx].offsetMs
                $endIdx = [math]::Min($wordBoundaries.Count - 1, $wbIdx + $sWords.Count - 1)
                $endMs = [int]($wordBoundaries[$endIdx].offsetMs + $wordBoundaries[$endIdx].durationMs)
                if ($endMs -le $startMs) { $endMs = $startMs + 400 }
                $segments += @{ text = $s; start_ms = $startMs; end_ms = $endMs }
                $wbIdx = $endIdx + 1
            }
        }
        if ($segments.Count -eq 0) {
            $dummyPcm = New-Object byte[] ([int]($durationMs * 48))
            $segments = Compute-AudioSentenceSegments -Content $Content -PcmBytes $dummyPcm -SampleRate 24000
        }

        if (-not (Test-Path $ContentAudioDir)) { New-Item -ItemType Directory -Path $ContentAudioDir -Force | Out-Null }
        if (-not (Test-Path $RootAudioDir)) { New-Item -ItemType Directory -Path $RootAudioDir -Force | Out-Null }

        $fileName = "$SafeId.m4a"
        [System.IO.File]::WriteAllBytes((Join-Path $ContentAudioDir $fileName), $m4aBytes)
        [System.IO.File]::WriteAllBytes((Join-Path $RootAudioDir $fileName), $m4aBytes)

        $sizeKb = [math]::Round($m4aBytes.Length / 1024.0, 1)
        Write-Host "[Podcast Edge Neural] Hazir: $fileName ($sizeKb KB, $([math]::Round($durationMs/1000.0, 1)) sn)" -ForegroundColor Green

        $payload = @{
            ok                = $true
            model             = "edge-neural-tts"
            voice             = $EdgeVoice
            file_name         = $fileName
            audio_url         = "https://line-reader.pages.dev/audio/$fileName"
            local_preview_url = "/audio/$fileName"
            duration_ms       = $durationMs
            size_kb           = $sizeKb
            audio_segments    = $segments
        }
        return @{ StatusCode = 200; Body = ($payload | ConvertTo-Json -Depth 8 -Compress) }
    }
    finally {
        Remove-Item -Path $inJson, $outMp3, $outMeta -Force -ErrorAction SilentlyContinue
    }
}

$script:ActiveAudioJobs = @{}

function Invoke-KokoroLocalTtsAudio([string]$SafeId, [string]$KokoroVoice, [string]$Content) {
    $scriptPath = Join-Path $PSScriptRoot "kokoro_tts.mjs"
    if (-not (Test-Path $scriptPath)) {
        return @{ StatusCode = 500; Body = (@{ ok = $false; message = "kokoro_tts.mjs bulunamadı." } | ConvertTo-Json -Compress) }
    }

    $kokoroPkgDir = Join-Path $PSScriptRoot "node_modules\kokoro-js"
    if (-not (Test-Path $kokoroPkgDir)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; message = "Kokoro TTS henüz kurulmamış. PowerShell'de tools\article_studio klasörüne girip 'npm install' çalıştırın." } | ConvertTo-Json -Compress)
        }
    }

    $tmpDir = [System.IO.Path]::GetTempPath()
    $jobId = "$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    $inJson = Join-Path $tmpDir "lr_kokoro_${jobId}.json"
    $outWav = Join-Path $tmpDir "lr_kokoro_${jobId}.wav"
    $outMeta = Join-Path $tmpDir "lr_kokoro_${jobId}.meta.json"
    $progressJson = Join-Path $tmpDir "lr_kokoro_${jobId}.progress.json"
    $stderrLog = Join-Path $tmpDir "lr_kokoro_${jobId}.err.log"

    $inPayload = (@{ text = $Content; voice = $KokoroVoice } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText($inJson, $inPayload, (New-Object System.Text.UTF8Encoding($false)))

    $initProgress = (@{
        phase     = "starting"
        completed = 0
        total     = 0
        percent   = 2
        elapsedMs = 0
        etaMs     = $null
        message   = "Kokoro AI başlatılıyor..."
    } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText($progressJson, $initProgress, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "[Kokoro Local TTS] Asenkron is baslatildi ($jobId): $KokoroVoice -> $SafeId ..." -ForegroundColor Cyan

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "node"
    $psi.Arguments = "`"$scriptPath`" `"$inJson`" `"$outWav`" `"$outMeta`" `"$progressJson`""
    $psi.WorkingDirectory = $PSScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $false
    $psi.RedirectStandardOutput = $false

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()

    $script:ActiveAudioJobs[$jobId] = @{
        Process      = $proc
        SafeId       = $SafeId
        KokoroVoice  = $KokoroVoice
        Content      = $Content
        InJson       = $inJson
        OutWav       = $outWav
        OutMeta      = $outMeta
        ProgressJson = $progressJson
        StderrLog    = $stderrLog
        StartedAtMs  = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }

    return @{
        StatusCode = 200
        Body       = (@{
            ok         = $true
            pending    = $true
            job_id     = $jobId
            percent    = 2
            elapsed_ms = 0
            eta_ms     = $null
            message    = "Kokoro AI başlatılıyor..."
        } | ConvertTo-Json -Compress)
    }
}

function Get-KokoroAudioJobStatus([string]$JobId) {
    if ([string]::IsNullOrWhiteSpace($JobId) -or -not $script:ActiveAudioJobs.ContainsKey($JobId)) {
        return @{
            StatusCode = 404
            Body       = (@{ ok = $false; message = "Ses üretim işi bulunamadı ($JobId)." } | ConvertTo-Json -Compress)
        }
    }

    $job = $script:ActiveAudioJobs[$JobId]
    $proc = $job.Process
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $elapsedMs = [int]([math]::Max(0, $nowMs - $job.StartedAtMs))

    if (-not $proc.HasExited) {
        $prog = @{
            phase     = "synthesizing"
            completed = 0
            total     = 0
            percent   = 5
            etaMs     = $null
            message   = "Kokoro AI çalışıyor..."
        }
        if (Test-Path $job.ProgressJson) {
            try {
                $rawProg = [System.IO.File]::ReadAllText($job.ProgressJson, [System.Text.Encoding]::UTF8)
                if (-not [string]::IsNullOrWhiteSpace($rawProg)) {
                    $parsed = $rawProg | ConvertFrom-Json
                    if ($null -ne $parsed.percent) { $prog.percent = [int]$parsed.percent }
                    if ($null -ne $parsed.completed) { $prog.completed = [int]$parsed.completed }
                    if ($null -ne $parsed.total) { $prog.total = [int]$parsed.total }
                    if ($null -ne $parsed.etaMs) { $prog.etaMs = [int]$parsed.etaMs }
                    if ($parsed.phase) { $prog.phase = [string]$parsed.phase }
                    if ($parsed.message) { $prog.message = [string]$parsed.message }
                }
            } catch {}
        }

        return @{
            StatusCode = 200
            Body       = (@{
                ok         = $true
                pending    = $true
                job_id     = $JobId
                phase      = $prog.phase
                completed  = $prog.completed
                total      = $prog.total
                percent    = $prog.percent
                elapsed_ms = $elapsedMs
                eta_ms     = $prog.etaMs
                message    = $prog.message
            } | ConvertTo-Json -Compress)
        }
    }

    # Süreç tamamlandı -> M4A dönüştür, kaydet ve temizle
    try {
        $exitCode = $proc.ExitCode
        $stderrText = ""
        if ($proc.StartInfo.RedirectStandardError) {
            try { $stderrText = $proc.StandardError.ReadToEnd().Trim() } catch {}
        }
        if ([string]::IsNullOrWhiteSpace($stderrText) -and (Test-Path $job.ProgressJson)) {
            try {
                $pErr = ([System.IO.File]::ReadAllText($job.ProgressJson, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
                if ($pErr.error) { $stderrText = [string]$pErr.error }
            } catch {}
        }
        $proc.Dispose()

        if ($exitCode -ne 0 -or -not (Test-Path $job.OutWav)) {
            $errMsg = if ($stderrText) { $stderrText } else { "Kokoro TTS çıkış kodu: $exitCode" }
            return @{
                StatusCode = 500
                Body       = (@{ ok = $false; pending = $false; message = "Kokoro TTS hatası: $errMsg" } | ConvertTo-Json -Compress)
            }
        }

        $wavBytes = [System.IO.File]::ReadAllBytes($job.OutWav)
        $m4aBytes = Convert-WavBytesToM4aBytes -WavBytes $wavBytes

        $durationMs = 0
        $segments = @()

        # 1) Öncelik: Yerel RTX 5060 Whisper ile milisaniye hassasiyetinde cümle hizalama
        $localAlign = Invoke-LocalWhisperAlignAudio -AudioPath $job.OutWav -Content $job.Content
        if ($null -ne $localAlign -and $localAlign.ok -and $null -ne $localAlign.segments -and $localAlign.segments.Count -gt 0) {
            $segments = @($localAlign.segments)
            if ($localAlign.duration_ms -gt 0) { $durationMs = [int]$localAlign.duration_ms }
        }

        # 2) Yedek: TTS betiğinin kendi ürettiği p/s/start_ms/end_ms zaman damgaları
        if ($segments.Count -eq 0 -and (Test-Path $job.OutMeta)) {
            $metaObj = (Get-Content -Path $job.OutMeta -Raw -Encoding UTF8) | ConvertFrom-Json
            if ($metaObj.durationMs) { $durationMs = [int]$metaObj.durationMs }
            if ($null -ne $metaObj.segments) {
                $segIdx = 0
                foreach ($seg in $metaObj.segments) {
                    $pVal = if ($null -ne $seg.PSObject.Properties["p"]) { [int]$seg.p } else { 0 }
                    $sVal = if ($null -ne $seg.PSObject.Properties["s"]) { [int]$seg.s } else { $segIdx }
                    $segments += [ordered]@{
                        p        = $pVal
                        s        = $sVal
                        start_ms = [int]$seg.start_ms
                        end_ms   = [int]$seg.end_ms
                    }
                    $segIdx++
                }
            }
        }
        if ($durationMs -le 0) {
            $pcmLen = [math]::Max(0, $wavBytes.Length - 44)
            $durationMs = [int][math]::Round((($pcmLen / 2.0) * 1000.0) / 24000.0)
        }
        if ($segments.Count -eq 0) {
            $pcmBytes = if ($wavBytes.Length -gt 44) { $wavBytes[44..($wavBytes.Length - 1)] } else { [byte[]]@() }
            $segments = Compute-AudioSentenceSegments -Content $job.Content -PcmBytes $pcmBytes -SampleRate 24000
        }

        if (-not (Test-Path $ContentAudioDir)) { New-Item -ItemType Directory -Path $ContentAudioDir -Force | Out-Null }
        if (-not (Test-Path $RootAudioDir)) { New-Item -ItemType Directory -Path $RootAudioDir -Force | Out-Null }

        $fileName = "$($job.SafeId).m4a"
        [System.IO.File]::WriteAllBytes((Join-Path $ContentAudioDir $fileName), $m4aBytes)
        [System.IO.File]::WriteAllBytes((Join-Path $RootAudioDir $fileName), $m4aBytes)

        $sizeKb = [math]::Round($m4aBytes.Length / 1024.0, 1)
        Write-Host "[Kokoro Local TTS] Hazir: $fileName ($sizeKb KB, $([math]::Round($durationMs/1000.0, 1)) sn, $($segments.Count) cumle, uretim: $([math]::Round($elapsedMs/1000.0, 1)) sn)" -ForegroundColor Green

        $payload = @{
            ok                = $true
            pending           = $false
            model             = "kokoro-82m-local"
            voice             = $job.KokoroVoice
            file_name         = $fileName
            audio_url         = "https://line-reader.pages.dev/audio/$fileName"
            local_preview_url = "/audio/$fileName"
            duration_ms       = $durationMs
            elapsed_ms        = $elapsedMs
            size_kb           = $sizeKb
            audio_segments    = $segments
        }
        return @{ StatusCode = 200; Body = ($payload | ConvertTo-Json -Depth 8 -Compress) }
    }
    finally {
        $script:ActiveAudioJobs.Remove($JobId)
        Remove-Item -Path $job.InJson, $job.OutWav, $job.OutMeta, $job.ProgressJson, "$($job.ProgressJson).tmp", $job.StderrLog -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-ChatterboxGpuTtsAudio([string]$SafeId, [string]$Preset, [string]$Content) {
    $scriptPath = Join-Path $PSScriptRoot "chatterbox_tts.py"
    $venvPython = Join-Path $PSScriptRoot ".venv_chatterbox\Scripts\python.exe"
    if (-not (Test-Path $scriptPath)) {
        return @{ StatusCode = 500; Body = (@{ ok = $false; message = "chatterbox_tts.py bulunamadı." } | ConvertTo-Json -Compress) }
    }
    if (-not (Test-Path $venvPython)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; message = "Chatterbox GPU henüz kurulmamış. PowerShell'de tools\article_studio klasöründe '.\install_chatterbox.ps1' çalıştırın." } | ConvertTo-Json -Compress)
        }
    }

    $tmpDir = [System.IO.Path]::GetTempPath()
    $jobId = "cb_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    $inJson = Join-Path $tmpDir "lr_cb_${jobId}.json"
    $outWav = Join-Path $tmpDir "lr_cb_${jobId}.wav"
    $outMeta = Join-Path $tmpDir "lr_cb_${jobId}.meta.json"
    $progressJson = Join-Path $tmpDir "lr_cb_${jobId}.progress.json"
    $stderrLog = Join-Path $tmpDir "lr_cb_${jobId}.err.log"

    $inPayload = (@{ text = $Content; voice = $Preset } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText($inJson, $inPayload, (New-Object System.Text.UTF8Encoding($false)))

    $initProgress = (@{
        phase     = "starting"
        completed = 0
        total     = 0
        percent   = 2
        elapsedMs = 0
        etaMs     = $null
        message   = "Chatterbox GPU (RTX 5060) başlatılıyor..."
    } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText($progressJson, $initProgress, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "[Chatterbox GPU TTS] Asenkron is baslatildi ($jobId): $Preset -> $SafeId ..." -ForegroundColor Magenta

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $venvPython
    $psi.Arguments = "`"$scriptPath`" `"$inJson`" `"$outWav`" `"$outMeta`" `"$progressJson`""
    $psi.WorkingDirectory = $PSScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $false
    $psi.RedirectStandardOutput = $false

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()

    $script:ActiveAudioJobs[$jobId] = @{
        Process      = $proc
        SafeId       = $SafeId
        KokoroVoice  = "chatterbox:$Preset"
        Content      = $Content
        InJson       = $inJson
        OutWav       = $outWav
        OutMeta      = $outMeta
        ProgressJson = $progressJson
        StderrLog    = $stderrLog
        StartedAtMs  = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }

    return @{
        StatusCode = 200
        Body       = (@{
            ok         = $true
            pending    = $true
            job_id     = $jobId
            percent    = 2
            elapsed_ms = 0
            eta_ms     = $null
            message    = "Chatterbox GPU (RTX 5060) başlatılıyor..."
        } | ConvertTo-Json -Compress)
    }
}

function Invoke-F5TtsGpuAudio([string]$SafeId, [string]$Preset, [string]$Content) {
    $scriptPath = Join-Path $PSScriptRoot "f5_tts_runner.py"
    $venvPython = Join-Path $PSScriptRoot ".venv_f5tts\Scripts\python.exe"
    if (-not (Test-Path $scriptPath)) {
        return @{ StatusCode = 500; Body = (@{ ok = $false; message = "f5_tts_runner.py bulunamadı." } | ConvertTo-Json -Compress) }
    }
    if (-not (Test-Path $venvPython)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; message = "F5-TTS GPU henüz kurulmamış. PowerShell'de tools\article_studio klasöründe '.\install_f5tts.ps1' çalıştırın." } | ConvertTo-Json -Compress)
        }
    }

    $tmpDir = [System.IO.Path]::GetTempPath()
    $jobId = "f5_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())"
    $inJson = Join-Path $tmpDir "lr_f5_${jobId}.json"
    $outWav = Join-Path $tmpDir "lr_f5_${jobId}.wav"
    $outMeta = Join-Path $tmpDir "lr_f5_${jobId}.meta.json"
    $progressJson = Join-Path $tmpDir "lr_f5_${jobId}.progress.json"
    $stderrLog = Join-Path $tmpDir "lr_f5_${jobId}.err.log"

    $inPayload = (@{ text = $Content; voice = $Preset } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText($inJson, $inPayload, (New-Object System.Text.UTF8Encoding($false)))

    $initProgress = (@{
        phase     = "starting"
        completed = 0
        total     = 0
        percent   = 2
        elapsedMs = 0
        etaMs     = $null
        message   = "F5-TTS Diffusion (RTX 5060) başlatılıyor..."
    } | ConvertTo-Json -Compress)
    [System.IO.File]::WriteAllText($progressJson, $initProgress, (New-Object System.Text.UTF8Encoding($false)))

    Write-Host "[F5-TTS GPU] Asenkron is baslatildi ($jobId): $Preset -> $SafeId ..." -ForegroundColor Cyan

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $venvPython
    $psi.Arguments = "`"$scriptPath`" `"$inJson`" `"$outWav`" `"$outMeta`" `"$progressJson`""
    $psi.WorkingDirectory = $PSScriptRoot
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardError = $false
    $psi.RedirectStandardOutput = $false

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()

    $script:ActiveAudioJobs[$jobId] = @{
        Process      = $proc
        SafeId       = $SafeId
        KokoroVoice  = "f5tts:$Preset"
        Content      = $Content
        InJson       = $inJson
        OutWav       = $outWav
        OutMeta      = $outMeta
        ProgressJson = $progressJson
        StderrLog    = $stderrLog
        StartedAtMs  = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    }

    return @{
        StatusCode = 200
        Body       = (@{
            ok         = $true
            pending    = $true
            job_id     = $jobId
            percent    = 2
            elapsed_ms = 0
            eta_ms     = $null
            message    = "F5-TTS Diffusion (RTX 5060) başlatılıyor..."
        } | ConvertTo-Json -Compress)
    }
}

function Invoke-GeminiGenerateAudio([string]$RawJson) {
    $reqData = $RawJson | ConvertFrom-Json
    $rawId = if ($reqData.id) { ([string]$reqData.id).Trim() } else { "article-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())" }
    $safeId = [regex]::Replace($rawId.ToLowerInvariant(), '[^a-z0-9_-]+', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($safeId)) { $safeId = "article-audio" }

    $level = if ($reqData.level) { ([string]$reqData.level).Trim().ToUpperInvariant() } else { "B1" }
    $voiceName = if ($reqData.voiceName) { ([string]$reqData.voiceName).Trim() } else { "Kore" }
    $content = if ($reqData.content) { ([string]$reqData.content).Replace("`r`n", "`n").Trim() } else { "" }

    if ([string]::IsNullOrWhiteSpace($content)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; message = "Ses üretmek için önce makale içeriği yazın veya oluşturun." } | ConvertTo-Json -Compress)
        }
    }

    if ($voiceName.StartsWith("f5tts:")) {
        $f5Preset = $voiceName.Substring(6).Trim()
        return Invoke-F5TtsGpuAudio -SafeId $safeId -Preset $f5Preset -Content $content
    }

    if ($voiceName.StartsWith("chatterbox:")) {
        $cbPreset = $voiceName.Substring(11).Trim()
        return Invoke-ChatterboxGpuTtsAudio -SafeId $safeId -Preset $cbPreset -Content $content
    }

    if ($voiceName.StartsWith("kokoro:")) {
        $kokoroVoice = $voiceName.Substring(7).Trim()
        return Invoke-KokoroLocalTtsAudio -SafeId $safeId -KokoroVoice $kokoroVoice -Content $content
    }

    if ($voiceName.StartsWith("edge:")) {
        $edgeVoice = $voiceName.Substring(5).Trim()
        return Invoke-EdgeNeuralTtsAudio -SafeId $safeId -EdgeVoice $edgeVoice -Content $content
    }

    $cfg = Get-AdminConfig
    if ([string]::IsNullOrWhiteSpace($cfg.geminiApiKey)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; needsKey = $true; message = "Önce Gemini API anahtarınızı girip kaydedin (veya API anahtarsız Edge Neural sesi seçin)." } | ConvertTo-Json -Compress)
        }
    }

    $preferPro = $false
    if ($voiceName.StartsWith("pro:")) {
        $preferPro = $true
        $voiceName = $voiceName.Substring(4).Trim()
    }

    $styleHint = if ($preferPro) {
        "Perform the following English article as a real, deeply engaging human podcast storyteller having a warm conversation with a friend. Use natural subtle breaths, brief thoughtful micro-pauses before key insights, organic emotional inflection, and gentle emphasis on important words—never robotic or monotonous. Read ONLY the article text below, without adding any intro or outro:"
    } elseif ($level -in @("A1", "A2")) {
        "Read the following English learning article aloud in a warm, friendly, clear, unhurried podcast host voice suited for beginner learners. Pause briefly between sentences and slightly longer between paragraphs. Read ONLY the article text below, without adding any intro or outro:"
    } else {
        "Read the following English article aloud in a warm, natural, engaging human podcast narrator voice with clear articulation, natural rhythm, brief pauses between sentences, and slightly longer pauses between paragraphs. Read ONLY the article text below, without adding any intro or outro:"
    }

    $requestObj = @{
        contents = @(
            @{
                role  = "user"
                parts = @(
                    @{ text = "$styleHint`n`n$content" }
                )
            }
        )
        generationConfig = @{
            responseModalities = @("AUDIO")
            speechConfig       = @{
                voiceConfig = @{
                    prebuiltVoiceConfig = @{
                        voiceName = $voiceName
                    }
                }
            }
        }
    }
    $requestBody = $requestObj | ConvertTo-Json -Depth 10 -Compress

    $ttsModels = if ($preferPro) {
        @("gemini-2.5-pro-preview-tts", "gemini-2.5-flash-preview-tts")
    } else {
        @("gemini-2.5-flash-preview-tts", "gemini-2.5-pro-preview-tts")
    }
    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12

    $lastErrorMsg = "Gemini podcast sesi üretemedi."
    $lastStatus = 502

    foreach ($modelName in $ttsModels) {
        Write-Host "[Podcast AI] Ses uretiliyor: $modelName ($voiceName) -> $safeId ..." -ForegroundColor Cyan
        $endpoint = "https://generativelanguage.googleapis.com/v1beta/models/${modelName}:generateContent?key=$([System.Uri]::EscapeDataString($cfg.geminiApiKey))"
        $webReq = [System.Net.HttpWebRequest]::Create($endpoint)
        $webReq.Method = "POST"
        $webReq.Timeout = 120000
        $webReq.Accept = "application/json"
        $webReq.ContentType = "application/json; charset=utf-8"

        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($requestBody)
        $webReq.ContentLength = $bodyBytes.Length
        $reqStream = $webReq.GetRequestStream()
        try {
            $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        finally {
            $reqStream.Dispose()
        }

        try {
            $webRes = $webReq.GetResponse()
            $reader = New-Object System.IO.StreamReader($webRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try {
                $resText = $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
                $webRes.Close()
            }

            $parsedRes = $resText | ConvertFrom-Json
            $base64Audio = ""
            $mimeType = "audio/L16;codec=pcm;rate=24000"
            if ($null -ne $parsedRes.candidates -and $parsedRes.candidates.Count -gt 0) {
                $parts = $parsedRes.candidates[0].content.parts
                foreach ($part in $parts) {
                    if ($null -ne $part.PSObject.Properties["inlineData"] -and $null -ne $part.inlineData -and $part.inlineData.data) {
                        $base64Audio = [string]$part.inlineData.data
                        if ($part.inlineData.mimeType) { $mimeType = [string]$part.inlineData.mimeType }
                        break
                    }
                }
            }

            if ([string]::IsNullOrWhiteSpace($base64Audio)) {
                $lastErrorMsg = "Gemini ses verisi döndürmedi ($modelName)."
                continue
            }

            $rawAudioBytes = [Convert]::FromBase64String($base64Audio)
            $sampleRate = 24000
            if ($mimeType -match 'rate=(\d+)') {
                $sampleRate = [int]$Matches[1]
            }

            $isAlreadyWav = ($rawAudioBytes.Length -ge 12 -and $rawAudioBytes[0] -eq 82 -and $rawAudioBytes[1] -eq 73 -and $rawAudioBytes[2] -eq 70 -and $rawAudioBytes[3] -eq 70)
            $pcmBytes = if ($isAlreadyWav -and $rawAudioBytes.Length -gt 44) {
                $slice = New-Object byte[] ($rawAudioBytes.Length - 44)
                [Array]::Copy($rawAudioBytes, 44, $slice, 0, $slice.Length)
                $slice
            } else {
                $rawAudioBytes
            }
            $wavBytes = if ($isAlreadyWav) { $rawAudioBytes } else { Convert-PcmToWavBytes -PcmBytes $pcmBytes -SampleRate $sampleRate }

            $m4aBytes = Convert-WavBytesToM4aBytes -WavBytes $wavBytes
            $durationMs = [int][math]::Round((($pcmBytes.Length / 2.0) * 1000.0) / $sampleRate)
            $segments = Try-AlignAudioSegmentsViaWorker -WavBytes $wavBytes -Content $content -DurationMs $durationMs
            if ($null -eq $segments -or $segments.Count -eq 0) {
                $segments = Compute-AudioSentenceSegments -Content $content -PcmBytes $pcmBytes -SampleRate $sampleRate
            }

            if (-not (Test-Path $ContentAudioDir)) { New-Item -ItemType Directory -Path $ContentAudioDir -Force | Out-Null }
            if (-not (Test-Path $RootAudioDir)) { New-Item -ItemType Directory -Path $RootAudioDir -Force | Out-Null }

            $fileName = "$safeId.m4a"
            $contentAudioFile = Join-Path $ContentAudioDir $fileName
            $rootAudioFile = Join-Path $RootAudioDir $fileName
            [System.IO.File]::WriteAllBytes($contentAudioFile, $m4aBytes)
            [System.IO.File]::WriteAllBytes($rootAudioFile, $m4aBytes)

            $sizeKb = [math]::Round($m4aBytes.Length / 1024.0, 1)
            Write-Host "[Podcast AI] Hazir: $fileName ($sizeKb KB, $([math]::Round($durationMs/1000.0, 1)) sn, $($segments.Count) cumle)" -ForegroundColor Green

            $payload = @{
                ok                = $true
                model             = $modelName
                voice             = $voiceName
                file_name         = $fileName
                audio_url         = "https://line-reader.pages.dev/audio/$fileName"
                local_preview_url = "/audio/$fileName"
                duration_ms       = $durationMs
                size_kb           = $sizeKb
                audio_segments    = $segments
            }
            return @{
                StatusCode = 200
                Body       = ($payload | ConvertTo-Json -Depth 8 -Compress)
            }
        }
        catch [System.Net.WebException] {
            $errRes = $_.Exception.Response
            if ($null -ne $errRes) {
                $code = [int]$errRes.StatusCode
                $lastStatus = $code
                $reader = New-Object System.IO.StreamReader($errRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $errBody = $reader.ReadToEnd() } finally { $reader.Dispose(); $errRes.Close() }
                try {
                    $errJson = $errBody | ConvertFrom-Json
                    $lastErrorMsg = if ($errJson.error -and $errJson.error.message) {
                        "Gemini TTS hatası ($modelName / HTTP $code): $($errJson.error.message)"
                    } else {
                        "Gemini TTS hatası ($modelName / HTTP $code)."
                    }
                } catch {
                    $lastErrorMsg = "Gemini TTS hatası ($modelName / HTTP $code)."
                }
                Write-Host "[Podcast AI] $modelName -> HTTP $code" -ForegroundColor Yellow
                if ($code -eq 400 -or $code -eq 401 -or $code -eq 403) { break }
            } else {
                $lastStatus = 502
                $lastErrorMsg = "Gemini TTS sunucusuna bağlanılamadı: $($_.Exception.Message)"
                break
            }
        }
        catch {
            $lastStatus = 500
            $lastErrorMsg = "Podcast sesi oluşturulamadı: $($_.Exception.Message)"
        }
    }

    return @{
        StatusCode = $lastStatus
        Body       = (@{ ok = $false; message = $lastErrorMsg } | ConvertTo-Json -Compress)
    }
}

function Convert-AudioFileToTempWavFile([string]$InputPath) {
    Add-Type -AssemblyName System.Runtime.WindowsRuntime
    $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Count -eq 1
    })[0]
    $asTaskProgress = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncActionWithProgress`1'
    })[0]

    $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType=WindowsRuntime]
    $null = [Windows.Media.Transcoding.MediaTranscoder, Windows.Media.Transcoding, ContentType=WindowsRuntime]
    $null = [Windows.Media.MediaProperties.MediaEncodingProfile, Windows.Media.MediaProperties, ContentType=WindowsRuntime]
    $null = [Windows.Media.MediaProperties.AudioEncodingQuality, Windows.Media.MediaProperties, ContentType=WindowsRuntime]

    $tempWav = Join-Path ([System.IO.Path]::GetTempPath()) "lr_align_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()).wav"
    [System.IO.File]::WriteAllBytes($tempWav, [byte[]]@())

    $srcTask = $asTaskGeneric.MakeGenericMethod([Windows.Storage.StorageFile]).Invoke($null, @([Windows.Storage.StorageFile]::GetFileFromPathAsync($InputPath)))
    $srcTask.Wait() | Out-Null
    $srcFile = $srcTask.Result

    $dstTask = $asTaskGeneric.MakeGenericMethod([Windows.Storage.StorageFile]).Invoke($null, @([Windows.Storage.StorageFile]::GetFileFromPathAsync($tempWav)))
    $dstTask.Wait() | Out-Null
    $dstFile = $dstTask.Result

    $profile = [Windows.Media.MediaProperties.MediaEncodingProfile]::CreateWav([Windows.Media.MediaProperties.AudioEncodingQuality]::Low)
    $transcoder = New-Object Windows.Media.Transcoding.MediaTranscoder
    $prepTask = $asTaskGeneric.MakeGenericMethod([Windows.Media.Transcoding.PrepareTranscodeResult]).Invoke($null, @($transcoder.PrepareFileTranscodeAsync($srcFile, $dstFile, $profile)))
    $prepTask.Wait() | Out-Null
    $prep = $prepTask.Result
    if (-not $prep.CanTranscode) {
        Remove-Item -Path $tempWav -Force -ErrorAction SilentlyContinue
        throw "Ses -> WAV donusumu baslatilamadi ($($prep.FailureReason))."
    }
    $runTask = $asTaskProgress.MakeGenericMethod([double]).Invoke($null, @($prep.TranscodeAsync()))
    $runTask.Wait() | Out-Null
    return $tempWav
}

function Invoke-LocalWhisperAlignAudio {
    param(
        [string]$AudioPath,
        [string]$Content
    )

    $scriptPath = Join-Path $PSScriptRoot "whisper_align.py"
    if (-not (Test-Path $scriptPath) -or -not (Test-Path $AudioPath) -or [string]::IsNullOrWhiteSpace($Content)) {
        return $null
    }

    $venvPython = $null
    foreach ($candidate in @(
        (Join-Path $PSScriptRoot ".venv_f5tts\Scripts\python.exe"),
        (Join-Path $PSScriptRoot ".venv_chatterbox\Scripts\python.exe")
    )) {
        if (Test-Path $candidate) { $venvPython = $candidate; break }
    }
    if (-not $venvPython) { return $null }

    $tmpDir = [System.IO.Path]::GetTempPath()
    $stamp = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $txtPath = Join-Path $tmpDir "lr_align_${stamp}.txt"
    $outPath = Join-Path $tmpDir "lr_align_${stamp}.json"
    $tempWav = $null

    try {
        [System.IO.File]::WriteAllText($txtPath, $Content, (New-Object System.Text.UTF8Encoding($false)))
        $wavForAlign = $AudioPath
        if (-not $AudioPath.ToLowerInvariant().EndsWith(".wav")) {
            $tempWav = Convert-AudioFileToTempWavFile -InputPath $AudioPath
            $wavForAlign = $tempWav
        }

        Write-Host "[Whisper Yerel Hizalama] RTX GPU ile kelime bazli senkronizasyon calisiyor..." -ForegroundColor Cyan
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $venvPython
        $psi.Arguments = "`"$scriptPath`" `"$wavForAlign`" `"$txtPath`" `"$outPath`""
        $psi.WorkingDirectory = $PSScriptRoot
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $false
        $psi.RedirectStandardError = $false

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        $null = $proc.Start()
        $finished = $proc.WaitForExit(120000)
        if (-not $finished) {
            try { $proc.Kill() } catch {}
            Write-Host "[Whisper Yerel Hizalama] Zaman asimi (120 sn)." -ForegroundColor Yellow
            return $null
        }
        $code = $proc.ExitCode
        $proc.Dispose()

        if ($code -eq 0 -and (Test-Path $outPath)) {
            $raw = [System.IO.File]::ReadAllText($outPath, [System.Text.Encoding]::UTF8)
            $parsed = $raw | ConvertFrom-Json
            if ($parsed.ok -and $null -ne $parsed.segments -and $parsed.segments.Count -gt 0) {
                $segs = @()
                foreach ($seg in $parsed.segments) {
                    $segs += [ordered]@{
                        p        = [int]$seg.p
                        s        = [int]$seg.s
                        start_ms = [int]$seg.start_ms
                        end_ms   = [int]$seg.end_ms
                    }
                }
                Write-Host "[Whisper Yerel Hizalama] Basarili ($($parsed.device)): $($segs.Count) cumle, $($parsed.word_count) kelime hizalandi." -ForegroundColor Green
                return @{
                    ok          = $true
                    duration_ms = [int]$parsed.duration_ms
                    segments    = $segs
                }
            }
        }
    }
    catch {
        Write-Host "[Whisper Yerel Hizalama] Hata, yedek yonteme gecildi: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    finally {
        Remove-Item -Path $txtPath, $outPath -Force -ErrorAction SilentlyContinue
        if ($tempWav) { Remove-Item -Path $tempWav -Force -ErrorAction SilentlyContinue }
    }
    return $null
}

function Try-AlignAudioSegmentsViaWorker {
    param(
        [byte[]]$WavBytes = $null,
        [string]$AudioUrl = "",
        [string]$Content,
        [int]$DurationMs = 0
    )

    try {
        $cfg = Get-AdminConfig
        if ([string]::IsNullOrWhiteSpace($cfg.workerUrl) -or [string]::IsNullOrWhiteSpace($cfg.adminSecret)) {
            return $null
        }
        $bodyObj = @{
            content     = $Content
            duration_ms = $DurationMs
        }
        if ($null -ne $WavBytes -and $WavBytes.Length -gt 0) {
            $bodyObj["audio_base64"] = [Convert]::ToBase64String($WavBytes)
        } elseif (-not [string]::IsNullOrWhiteSpace($AudioUrl)) {
            $bodyObj["audio_url"] = $AudioUrl.Trim()
        } else {
            return $null
        }
        $bodyJson = $bodyObj | ConvertTo-Json -Depth 4 -Compress
        $targetUrl = "$($cfg.workerUrl.TrimEnd('/'))/admin/align-audio"

        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
        $webReq = [System.Net.HttpWebRequest]::Create($targetUrl)
        $webReq.Method = "POST"
        $webReq.Timeout = 45000
        $webReq.Accept = "application/json"
        $webReq.ContentType = "application/json; charset=utf-8"
        $webReq.Headers.Add("X-Admin-Secret", $cfg.adminSecret)

        $bytes = [System.Text.Encoding]::UTF8.GetBytes($bodyJson)
        $webReq.ContentLength = $bytes.Length
        $reqStream = $webReq.GetRequestStream()
        try { $reqStream.Write($bytes, 0, $bytes.Length) } finally { $reqStream.Dispose() }

        $webRes = $webReq.GetResponse()
        $reader = New-Object System.IO.StreamReader($webRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $resText = $reader.ReadToEnd() } finally { $reader.Dispose(); $webRes.Close() }

        $parsed = $resText | ConvertFrom-Json
        if ($parsed.ok -and $null -ne $parsed.audio_segments -and $parsed.audio_segments.Count -gt 0) {
            Write-Host "[Podcast AI] Whisper gercek cumle zaman damgalari hizalandi ($($parsed.audio_segments.Count) cumle)." -ForegroundColor Cyan
            return @($parsed.audio_segments)
        }
    }
    catch {
        Write-Host "[Podcast AI] Whisper hizalama atlandi, yerel tahmine gecildi: $($_.Exception.Message)" -ForegroundColor Yellow
    }
    return $null
}

function Invoke-GeminiGenerateImage([string]$RawJson) {
    $cfg = Get-AdminConfig
    $reqData = @{}
    if (-not [string]::IsNullOrWhiteSpace($RawJson)) {
        $reqData = $RawJson | ConvertFrom-Json
    }

    $rawId = if ($reqData.id) { ([string]$reqData.id).Trim() } else { "article-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())" }
    $safeId = [regex]::Replace($rawId.ToLowerInvariant(), '[^a-z0-9_-]+', '-').Trim('-')
    if ([string]::IsNullOrWhiteSpace($safeId)) { $safeId = "article-cover" }

    $title = if ($reqData.title) { ([string]$reqData.title).Trim() } else { "" }
    $description = if ($reqData.description) { ([string]$reqData.description).Trim() } else { "" }
    $category = if ($reqData.category) { ([string]$reqData.category).Trim() } else { "General" }
    $contentSnippet = if ($reqData.content) { ([string]$reqData.content).Replace("`r`n", " ").Replace("`n", " ").Trim() } else { "" }
    if ($contentSnippet.Length -gt 240) { $contentSnippet = $contentSnippet.Substring(0, 240) }

    if ([string]::IsNullOrWhiteSpace($title)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; message = "Fotoğraf üretmek için önce makale başlığı yazın veya oluşturun." } | ConvertTo-Json -Compress)
        }
    }

    $imagePrompt = "Create a stunning, photorealistic editorial magazine cover photograph representing the article titled `"$title`" (Category: $category). $(if ($description) { "Concept: $description " } elseif ($contentSnippet) { "Context: $contentSnippet " })Cinematic natural lighting, crisp focus, National Geographic editorial photography aesthetic, 16:9 widescreen composition. Strictly NO text, NO words, NO letters, NO numbers, NO watermarks, NO logos anywhere in the image."

    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $imgBytes = $null
    $ext = ".jpg"
    $providerUsed = ""
    $lastErrorMsg = "Fotoğraf üretilemedi."

    # 1. Katman: Gemini Image Generation modelleri
    if (-not [string]::IsNullOrWhiteSpace($cfg.geminiApiKey)) {
        $imgModels = @("gemini-2.5-flash-image", "gemini-2.0-flash-exp-image-generation")
        $reqObj = @{
            contents = @(
                @{
                    role  = "user"
                    parts = @(@{ text = $imagePrompt })
                }
            )
            generationConfig = @{
                responseModalities = @("IMAGE", "TEXT")
            }
        }
        $reqBody = $reqObj | ConvertTo-Json -Depth 8 -Compress

        foreach ($mName in $imgModels) {
            try {
                Write-Host "[Kapak AI] Gemini ile fotograf uretiliyor: $mName -> $safeId ..." -ForegroundColor Cyan
                $endpoint = "https://generativelanguage.googleapis.com/v1beta/models/${mName}:generateContent?key=$([System.Uri]::EscapeDataString($cfg.geminiApiKey))"
                $webReq = [System.Net.HttpWebRequest]::Create($endpoint)
                $webReq.Method = "POST"
                $webReq.Timeout = 45000
                $webReq.Accept = "application/json"
                $webReq.ContentType = "application/json; charset=utf-8"
                $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($reqBody)
                $webReq.ContentLength = $bodyBytes.Length
                $reqStream = $webReq.GetRequestStream()
                try { $reqStream.Write($bodyBytes, 0, $bodyBytes.Length) } finally { $reqStream.Dispose() }

                $webRes = $webReq.GetResponse()
                $reader = New-Object System.IO.StreamReader($webRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
                try { $resText = $reader.ReadToEnd() } finally { $reader.Dispose(); $webRes.Close() }

                $parsed = $resText | ConvertFrom-Json
                if ($null -ne $parsed.candidates -and $parsed.candidates.Count -gt 0) {
                    foreach ($part in $parsed.candidates[0].content.parts) {
                        if ($null -ne $part.PSObject.Properties["inlineData"] -and $null -ne $part.inlineData -and $part.inlineData.data) {
                            $imgBytes = [Convert]::FromBase64String([string]$part.inlineData.data)
                            $mime = [string]$part.inlineData.mimeType
                            $ext = if ($mime -like "*png*") { ".png" } elseif ($mime -like "*webp*") { ".webp" } else { ".jpg" }
                            $providerUsed = $mName
                            break
                        }
                    }
                }
                if ($null -ne $imgBytes -and $imgBytes.Length -gt 2000) { break }
            }
            catch {
                $lastErrorMsg = "Gemini görsel hatası ($mName): $($_.Exception.Message)"
                Write-Host "[Kapak AI] $lastErrorMsg" -ForegroundColor Yellow
            }
        }
    }

    # 2. Katman: Cloudflare Workers AI (FLUX.1 Schnell)
    if (($null -eq $imgBytes -or $imgBytes.Length -le 2000) -and -not [string]::IsNullOrWhiteSpace($cfg.workerUrl) -and -not [string]::IsNullOrWhiteSpace($cfg.adminSecret)) {
        try {
            Write-Host "[Kapak AI] Cloudflare FLUX.1 Schnell deneniyor -> $safeId ..." -ForegroundColor Cyan
            $wfBody = (@{ title = $title; description = $description; category = $category } | ConvertTo-Json -Compress)
            $wfUrl = "$($cfg.workerUrl.TrimEnd('/'))/admin/generate-image"
            $wfReq = [System.Net.HttpWebRequest]::Create($wfUrl)
            $wfReq.Method = "POST"
            $wfReq.Timeout = 45000
            $wfReq.Accept = "application/json"
            $wfReq.ContentType = "application/json; charset=utf-8"
            $wfReq.Headers.Add("X-Admin-Secret", $cfg.adminSecret)
            $wfBytes = [System.Text.Encoding]::UTF8.GetBytes($wfBody)
            $wfReq.ContentLength = $wfBytes.Length
            $wfStream = $wfReq.GetRequestStream()
            try { $wfStream.Write($wfBytes, 0, $wfBytes.Length) } finally { $wfStream.Dispose() }
            $wfRes = $wfReq.GetResponse()
            $wfReader = New-Object System.IO.StreamReader($wfRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try { $wfText = $wfReader.ReadToEnd() } finally { $wfReader.Dispose(); $wfRes.Close() }
            $wfJson = $wfText | ConvertFrom-Json
            if ($wfJson.ok -and $wfJson.image_base64) {
                $imgBytes = [Convert]::FromBase64String([string]$wfJson.image_base64)
                $ext = ".jpg"
                $providerUsed = [string]$wfJson.provider
            }
        }
        catch {
            $lastErrorMsg = "Cloudflare FLUX hatası: $($_.Exception.Message)"
            Write-Host "[Kapak AI] $lastErrorMsg" -ForegroundColor Yellow
        }
    }

    # 3. Katman: Ücretsiz Pollinations Flux yedeği
    if ($null -eq $imgBytes -or $imgBytes.Length -le 2000) {
        try {
            Write-Host "[Kapak AI] Pollinations Flux yedegi deneniyor -> $safeId ..." -ForegroundColor Cyan
            $shortPrompt = "Editorial magazine photograph of $title, $category, cinematic lighting, photorealistic, no text"
            $seed = Get-Random -Minimum 1000 -Maximum 999999
            $pUrl = "https://image.pollinations.ai/prompt/$([System.Uri]::EscapeDataString($shortPrompt))?width=1024&height=576&nologo=true&seed=$seed"
            $pReq = [System.Net.HttpWebRequest]::Create($pUrl)
            $pReq.Method = "GET"
            $pReq.Timeout = 45000
            $pReq.UserAgent = "LineReaderStudio/1.0"
            $pRes = $pReq.GetResponse()
            $ms = New-Object System.IO.MemoryStream
            try {
                $pRes.GetResponseStream().CopyTo($ms)
                $candidateBytes = $ms.ToArray()
                if ($candidateBytes.Length -gt 4000) {
                    $imgBytes = $candidateBytes
                    $ext = ".jpg"
                    $providerUsed = "pollinations-flux"
                }
            }
            finally {
                $ms.Dispose()
                $pRes.Close()
            }
        }
        catch {
            $lastErrorMsg = "Yedek görsel servisi yanıt vermedi: $($_.Exception.Message)"
            Write-Host "[Kapak AI] $lastErrorMsg" -ForegroundColor Yellow
        }
    }

    if ($null -eq $imgBytes -or $imgBytes.Length -le 2000) {
        return @{
            StatusCode = 502
            Body       = (@{ ok = $false; message = $lastErrorMsg } | ConvertTo-Json -Compress)
        }
    }

    if (-not (Test-Path $ContentImagesDir)) { New-Item -ItemType Directory -Path $ContentImagesDir -Force | Out-Null }
    if (-not (Test-Path $RootImagesDir)) { New-Item -ItemType Directory -Path $RootImagesDir -Force | Out-Null }

    $fileName = "$safeId$ext"
    $contentImgPath = Join-Path $ContentImagesDir $fileName
    $rootImgPath = Join-Path $RootImagesDir $fileName
    [System.IO.File]::WriteAllBytes($contentImgPath, $imgBytes)
    [System.IO.File]::WriteAllBytes($rootImgPath, $imgBytes)

    $sizeKb = [int][math]::Round($imgBytes.Length / 1024.0)
    Write-Host "[Kapak AI] Hazir ($providerUsed): $fileName ($sizeKb KB)" -ForegroundColor Green

    return @{
        StatusCode = 200
        Body       = (@{
            ok                = $true
            image_url         = "https://line-reader.pages.dev/images/$fileName"
            local_preview_url = "/images/$fileName"
            size_kb           = $sizeKb
            provider          = $providerUsed
        } | ConvertTo-Json -Compress)
    }
}

function Forward-WorkerAdminRequest {
    param(
        [string]$RemotePath,
        [string]$HttpMethod,
        [string]$BodyText = ""
    )

    $cfg = Get-AdminConfig
    if ([string]::IsNullOrWhiteSpace($cfg.adminSecret)) {
        return @{
            StatusCode = 400
            Body       = (@{ ok = $false; message = "Önce yukarıdan Yönetici Şifresi (ADMIN_SECRET) girip kaydedin." } | ConvertTo-Json -Compress)
        }
    }

    [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
    $targetUrl = "$($cfg.workerUrl)$RemotePath"
    $webReq = [System.Net.HttpWebRequest]::Create($targetUrl)
    $webReq.Method = $HttpMethod
    $webReq.Timeout = 15000
    $webReq.Accept = "application/json"
    $webReq.Headers.Add("X-Admin-Secret", $cfg.adminSecret)

    if ($HttpMethod -ne "GET" -and -not [string]::IsNullOrWhiteSpace($BodyText)) {
        $webReq.ContentType = "application/json; charset=utf-8"
        $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($BodyText)
        $webReq.ContentLength = $bodyBytes.Length
        $reqStream = $webReq.GetRequestStream()
        try {
            $reqStream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        finally {
            $reqStream.Dispose()
        }
    }

    try {
        $webRes = $webReq.GetResponse()
        $reader = New-Object System.IO.StreamReader($webRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try {
            $resBody = $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
            $webRes.Close()
        }
        return @{
            StatusCode = [int]$webRes.StatusCode
            Body       = $resBody
        }
    }
    catch [System.Net.WebException] {
        $errRes = $_.Exception.Response
        if ($null -ne $errRes) {
            $reader = New-Object System.IO.StreamReader($errRes.GetResponseStream(), [System.Text.Encoding]::UTF8)
            try {
                $errBody = $reader.ReadToEnd()
            }
            finally {
                $reader.Dispose()
                $errRes.Close()
            }
            return @{
                StatusCode = [int]$errRes.StatusCode
                Body       = $errBody
            }
        }
        return @{
            StatusCode = 502
            Body       = (@{ ok = $false; message = "Cloudflare Worker sunucusuna ulaşılamadı: $($_.Exception.Message)" } | ConvertTo-Json -Compress)
        }
    }
}

if (-not (Test-Path $IndexHtmlPath)) {
    throw "Arayüz dosyası bulunamadı: $IndexHtmlPath"
}

$listener = $null
$boundPort = $Port
for ($candidate = $Port; $candidate -le ($Port + 10); $candidate++) {
    $tryListener = New-Object System.Net.HttpListener
    $tryListener.Prefixes.Add("http://127.0.0.1:$candidate/")
    try {
        $tryListener.Start()
        $listener = $tryListener
        $boundPort = $candidate
        break
    }
    catch {
        $tryListener.Close()
    }
}

if ($null -eq $listener) {
    throw "Yerel sunucu için uygun port bulunamadı ($Port..$($Port + 10))."
}

$url = "http://127.0.0.1:$boundPort/"
Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "  Line Reader - Makale Yonetim Paneli" -ForegroundColor White
Write-Host "  Adres : $url" -ForegroundColor Green
Write-Host "  Klasor: $ContentArticlesPath" -ForegroundColor DarkGray
Write-Host "  Kapatmak icin bu pencereyi kapatabilir veya Ctrl+C yapabilirsiniz." -ForegroundColor Yellow
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""

if (-not $NoBrowser) {
    Start-Process $url
}

$running = $true
try {
    while ($running -and $listener.IsListening) {
        try {
            $context = $listener.GetContext()
        }
        catch {
            break
        }

        $req = $context.Request
        $res = $context.Response
        $path = $req.Url.AbsolutePath.ToLowerInvariant()
        $method = $req.HttpMethod.ToUpperInvariant()

        try {
            if ($method -eq "GET" -and ($path -eq "/" -or $path -eq "/index.html")) {
                $html = Read-Utf8Text $IndexHtmlPath
                Send-Response -Response $res -StatusCode 200 -Body $html -ContentType "text/html; charset=utf-8"
            }
            elseif ($method -eq "GET" -and $path -eq "/api/articles") {
                $rawJson = Get-ArticlesRawJson
                Send-Response -Response $res -StatusCode 200 -Body $rawJson -ContentType "application/json; charset=utf-8"
            }
            elseif ($method -eq "GET" -and $path -eq "/api/status") {
                $status = Get-RepoStatus
                Send-JsonObject -Response $res -StatusCode 200 -Payload $status
            }
            elseif ($method -eq "POST" -and $path -eq "/api/save") {
                $body = Read-RequestBody $req
                $count = Validate-And-SaveArticles $body
                Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                    ok           = $true
                    articleCount = $count
                    message      = "Yerel olarak kaydedildi ($count makale)."
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/publish") {
                $body = Read-RequestBody $req
                $count = Validate-And-SaveArticles $body
                $savedJson = Read-Utf8Text $ContentArticlesPath
                $workerResult = Publish-ArticlesToWorker $savedJson
                $publishResult = Publish-ArticlesToGitHub -ArticleCount $count
                if ($workerResult.synced) {
                    $commitPart = if ($publishResult.commit) { " (GitHub: $($publishResult.commit))" } else { "" }
                    $publishResult.message = "⚡ Anında yayınlandı ($count makale)$commitPart! Telefonda 1-2 saniye içinde görünür."
                    $publishResult.published = $true
                }
                Send-JsonObject -Response $res -StatusCode 200 -Payload $publishResult
            }
            elseif ($method -eq "GET" -and $path -eq "/api/admin/config") {
                $cfg = Get-AdminConfig
                Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                    ok                        = $true
                    workerUrl                 = $cfg.workerUrl
                    hasSecret                 = -not [string]::IsNullOrWhiteSpace($cfg.adminSecret)
                    hasFirebaseServiceAccount = Test-Path $FirebaseServiceAccountPath
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/admin/firebase-config") {
                $body = Read-RequestBody $req
                try {
                    $parsedSa = $body | ConvertFrom-Json
                    if ([string]::IsNullOrWhiteSpace($parsedSa.project_id) -or [string]::IsNullOrWhiteSpace($parsedSa.client_email) -or [string]::IsNullOrWhiteSpace($parsedSa.private_key)) {
                        Send-JsonObject -Response $res -StatusCode 400 -Payload @{ ok = $false; message = "Geçersiz Firebase Service Account JSON dosyası." }
                    } else {
                        [System.IO.File]::WriteAllText($FirebaseServiceAccountPath, $body, [System.Text.UTF8Encoding]::new($false))
                        Send-JsonObject -Response $res -StatusCode 200 -Payload @{ ok = $true; projectId = $parsedSa.project_id; message = "Firebase Service Account bağlandı ($($parsedSa.project_id))." }
                    }
                } catch {
                    Send-JsonObject -Response $res -StatusCode 400 -Payload @{ ok = $false; message = "JSON okunamadı: $($_.Exception.Message)" }
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/admin/firebase-sync") {
                try {
                    $syncObj = Invoke-FirebaseAuthSync
                    if (-not $syncObj.ok) {
                        $errMsg = if ($syncObj.message) { $syncObj.message } else { "Firebase senkronizasyonu başarısız." }
                        Send-JsonObject -Response $res -StatusCode 500 -Payload @{ ok = $false; message = $errMsg }
                    } else {
                        $importPayload = (@{ action = "import_users"; prune_missing = $true; users = $syncObj.users } | ConvertTo-Json -Depth 6 -Compress)
                        $fwd = Forward-WorkerAdminRequest -RemotePath "/admin/users" -HttpMethod "POST" -BodyText $importPayload
                        Send-Response -Response $res -StatusCode $fwd.StatusCode -Body $fwd.Body -ContentType "application/json; charset=utf-8"
                    }
                } catch {
                    Send-JsonObject -Response $res -StatusCode 500 -Payload @{ ok = $false; message = "Firebase senkron hatası: $($_.Exception.Message)" }
                }
            }
            elseif ($method -eq "DELETE" -and $path -eq "/api/admin/firebase-user") {
                try {
                    $body = Read-RequestBody $req
                    $parsed = $body | ConvertFrom-Json
                    $email = ([string]$parsed.email).Trim().ToLowerInvariant()
                    $uid = ([string]$parsed.uid).Trim()
                    if ([string]::IsNullOrWhiteSpace($email)) {
                        Send-JsonObject -Response $res -StatusCode 400 -Payload @{ ok = $false; message = "E-posta belirtilmedi." }
                    } else {
                        $fbDeleted = $false
                        if (-not [string]::IsNullOrWhiteSpace($uid) -and (Test-Path $FirebaseServiceAccountPath)) {
                            try {
                                $fbRes = Invoke-FirebaseDeleteUser $uid
                                $fbDeleted = ($fbRes.ok -eq $true)
                            } catch {
                                # Firebase'de zaten silinmişse D1'den silmeye devam et
                            }
                        }
                        $delPayload = (@{ email = $email; delete_account = $true } | ConvertTo-Json -Compress)
                        $fwd = Forward-WorkerAdminRequest -RemotePath "/admin/users" -HttpMethod "DELETE" -BodyText $delPayload
                        if ($fwd.StatusCode -eq 200) {
                            $note = if ($fbDeleted) { " (Firebase + Panel)" } else { " (Panel)" }
                            Send-JsonObject -Response $res -StatusCode 200 -Payload @{ ok = $true; message = "$email kullanıcısı tamamen kaldırıldı$note." }
                        } else {
                            Send-Response -Response $res -StatusCode $fwd.StatusCode -Body $fwd.Body -ContentType "application/json; charset=utf-8"
                        }
                    }
                } catch {
                    Send-JsonObject -Response $res -StatusCode 500 -Payload @{ ok = $false; message = "Kullanıcı silme hatası: $($_.Exception.Message)" }
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/admin/config") {
                $body = Read-RequestBody $req
                $savedCfg = Save-AdminConfig $body
                Send-JsonObject -Response $res -StatusCode 200 -Payload $savedCfg
            }
            elseif ($path -eq "/api/admin/codes" -and ($method -in @("GET", "POST", "PATCH", "DELETE"))) {
                $body = if ($method -eq "GET") { "" } else { Read-RequestBody $req }
                $fwd = Forward-WorkerAdminRequest -RemotePath "/admin/codes" -HttpMethod $method -BodyText $body
                Send-Response -Response $res -StatusCode $fwd.StatusCode -Body $fwd.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($path -eq "/api/admin/users" -and ($method -in @("GET", "POST", "PATCH", "DELETE"))) {
                $body = if ($method -eq "GET") { "" } else { Read-RequestBody $req }
                $fwd = Forward-WorkerAdminRequest -RemotePath "/admin/users" -HttpMethod $method -BodyText $body
                Send-Response -Response $res -StatusCode $fwd.StatusCode -Body $fwd.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($path -eq "/api/admin/missing-words" -and ($method -in @("GET", "DELETE"))) {
                $body = if ($method -eq "GET") { "" } else { Read-RequestBody $req }
                $fwd = Forward-WorkerAdminRequest -RemotePath "/admin/missing-words" -HttpMethod $method -BodyText $body
                Send-Response -Response $res -StatusCode $fwd.StatusCode -Body $fwd.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($method -eq "GET" -and $path -eq "/api/ai/config") {
                $cfg = Get-AdminConfig
                Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                    ok           = $true
                    hasGeminiKey = -not [string]::IsNullOrWhiteSpace($cfg.geminiApiKey)
                    geminiModel  = $cfg.geminiModel
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/config") {
                $body = Read-RequestBody $req
                $savedAi = Save-AiConfig $body
                Send-JsonObject -Response $res -StatusCode 200 -Payload $savedAi
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/generate-article") {
                $body = Read-RequestBody $req
                $genRes = Invoke-GeminiGenerateArticle $body
                Send-Response -Response $res -StatusCode $genRes.StatusCode -Body $genRes.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/generate-audio") {
                $body = Read-RequestBody $req
                $audioRes = Invoke-GeminiGenerateAudio $body
                Send-Response -Response $res -StatusCode $audioRes.StatusCode -Body $audioRes.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($method -eq "GET" -and $path -eq "/api/ai/audio-status") {
                $jobId = $req.QueryString["job_id"]
                $statusRes = Get-KokoroAudioJobStatus $jobId
                Send-Response -Response $res -StatusCode $statusRes.StatusCode -Body $statusRes.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/upload-audio") {
                $body = Read-RequestBody $req
                $rawId = "article-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
                if ($body -match '"id"\s*:\s*"([^"]+)"') { $rawId = $Matches[1].Trim() }
                $safeId = [regex]::Replace($rawId.ToLowerInvariant(), '[^a-z0-9_-]+', '-').Trim('-')
                if ([string]::IsNullOrWhiteSpace($safeId)) { $safeId = "article-audio" }

                $durationMs = 0
                if ($body -match '"duration_ms"\s*:\s*(\d+)') { $durationMs = [int]$Matches[1] }

                $contentText = ""
                if ($body -match '"content_b64"\s*:\s*"([A-Za-z0-9+/=]+)"') {
                    try { $contentText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($Matches[1])) } catch {}
                }

                if ($body -match 'data:audio/([^;]+);base64,([A-Za-z0-9+/=]+)') {
                    $mimeSub = $Matches[1].ToLowerInvariant()
                    $rawBytes = [Convert]::FromBase64String($Matches[2])
                    $m4aBytes = $rawBytes

                    $alignSrcPath = $null
                    $tempAlignSrc = $null
                    try {
                        if ($mimeSub -like "*wav*") {
                            $tempAlignSrc = Join-Path ([System.IO.Path]::GetTempPath()) "lr_up_${safeId}_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()).wav"
                            [System.IO.File]::WriteAllBytes($tempAlignSrc, $rawBytes)
                            $alignSrcPath = $tempAlignSrc
                            $m4aBytes = Convert-WavBytesToM4aBytes -WavBytes $rawBytes
                        } elseif ($mimeSub -like "*mpeg*" -or $mimeSub -like "*mp3*") {
                            $tempAlignSrc = Join-Path ([System.IO.Path]::GetTempPath()) "lr_up_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()).mp3"
                            [System.IO.File]::WriteAllBytes($tempAlignSrc, $rawBytes)
                            $alignSrcPath = $tempAlignSrc
                            $m4aBytes = Convert-Mp3FileToM4aBytes -Mp3Path $tempAlignSrc
                        } else {
                            $tempAlignSrc = Join-Path ([System.IO.Path]::GetTempPath()) "lr_up_$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()).m4a"
                            [System.IO.File]::WriteAllBytes($tempAlignSrc, $rawBytes)
                            $alignSrcPath = $tempAlignSrc
                        }

                        if ($durationMs -le 0) {
                            $durationMs = [int][math]::Max(1000, [math]::Round(($m4aBytes.Length * 8.0) / 96.0))
                        }

                        $segments = @()
                        if (-not [string]::IsNullOrWhiteSpace($contentText)) {
                            # 1) Öncelik: Yerel RTX 5060 Whisper ile birebir kelime/cümle senkronizasyonu
                            $localAlign = Invoke-LocalWhisperAlignAudio -AudioPath $alignSrcPath -Content $contentText
                            if ($null -ne $localAlign -and $localAlign.ok -and $localAlign.segments.Count -gt 0) {
                                $segments = @($localAlign.segments)
                                if ($localAlign.duration_ms -gt 0) { $durationMs = [int]$localAlign.duration_ms }
                            }
                            # 2) Yedek: Cloudflare Worker Whisper
                            if ($segments.Count -eq 0) {
                                $segments = Try-AlignAudioSegmentsViaWorker -WavBytes $m4aBytes -Content $contentText -DurationMs $durationMs
                            }
                            # 3) Son çare: Karakter ağırlıklı tahmin
                            if ($null -eq $segments -or $segments.Count -eq 0) {
                                $dummyPcm = New-Object byte[] ([int]($durationMs * 48))
                                $segments = Compute-AudioSentenceSegments -Content $contentText -PcmBytes $dummyPcm -SampleRate 24000
                            }
                        }
                    } finally {
                        if ($tempAlignSrc) { Remove-Item -Path $tempAlignSrc -Force -ErrorAction SilentlyContinue }
                    }

                    if (-not (Test-Path $ContentAudioDir)) { New-Item -ItemType Directory -Path $ContentAudioDir -Force | Out-Null }
                    if (-not (Test-Path $RootAudioDir)) { New-Item -ItemType Directory -Path $RootAudioDir -Force | Out-Null }

                    $fileName = "$safeId.m4a"
                    [System.IO.File]::WriteAllBytes((Join-Path $ContentAudioDir $fileName), $m4aBytes)
                    [System.IO.File]::WriteAllBytes((Join-Path $RootAudioDir $fileName), $m4aBytes)

                    $sizeKb = [math]::Round($m4aBytes.Length / 1024.0, 1)
                    Write-Host "[Ses Yukle] Kaydedildi: $fileName ($sizeKb KB, $([math]::Round($durationMs/1000.0, 1)) sn, $($segments.Count) cumle)" -ForegroundColor Green

                    Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                        ok                = $true
                        file_name         = $fileName
                        audio_url         = "https://line-reader.pages.dev/audio/$fileName"
                        local_preview_url = "/audio/$fileName"
                        duration_ms       = $durationMs
                        size_kb           = $sizeKb
                        audio_segments    = $segments
                    }
                } else {
                    Send-JsonObject -Response $res -StatusCode 400 -Payload @{
                        ok      = $false
                        message = "Geçerli bir ses dosyası (.mp3, .wav, .m4a) seçin."
                    }
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/align-audio") {
                $body = Read-RequestBody $req
                $parsed = $body | ConvertFrom-Json
                $rawId = if ($parsed.id) { ([string]$parsed.id).Trim() } else { "" }
                $safeId = [regex]::Replace($rawId.ToLowerInvariant(), '[^a-z0-9_-]+', '-').Trim('-')
                $audioUrl = if ($parsed.audio_url) { ([string]$parsed.audio_url).Trim() } else { "" }
                $contentText = if ($parsed.content) { ([string]$parsed.content).Replace("`r`n", "`n").Trim() } else { "" }
                $durationMs = if ($parsed.duration_ms) { [int]$parsed.duration_ms } else { 0 }

                if ([string]::IsNullOrWhiteSpace($contentText)) {
                    Send-JsonObject -Response $res -StatusCode 400 -Payload @{ ok = $false; message = "Senkronize etmek için makale içeriği gerekli." }
                } else {
                    $localPath = $null
                    $localBytes = $null
                    if (-not [string]::IsNullOrWhiteSpace($safeId)) {
                        foreach ($ext in @(".m4a", ".mp3", ".wav")) {
                            $p1 = Join-Path $ContentAudioDir "$safeId$ext"
                            $p2 = Join-Path $RootAudioDir "$safeId$ext"
                            if (Test-Path $p1) { $localPath = $p1; $localBytes = [System.IO.File]::ReadAllBytes($p1); break }
                            if (Test-Path $p2) { $localPath = $p2; $localBytes = [System.IO.File]::ReadAllBytes($p2); break }
                        }
                    }
                    $segments = $null
                    $usedLocalWhisper = $false
                    if (-not [string]::IsNullOrWhiteSpace($localPath)) {
                        $localAlign = Invoke-LocalWhisperAlignAudio -AudioPath $localPath -Content $contentText
                        if ($null -ne $localAlign -and $localAlign.ok -and $localAlign.segments.Count -gt 0) {
                            $segments = @($localAlign.segments)
                            $usedLocalWhisper = $true
                        }
                    }
                    if ($null -eq $segments -or $segments.Count -eq 0) {
                        $segments = if ($null -ne $localBytes -and $localBytes.Length -gt 1024) {
                            Try-AlignAudioSegmentsViaWorker -WavBytes $localBytes -Content $contentText -DurationMs $durationMs
                        } else {
                            Try-AlignAudioSegmentsViaWorker -AudioUrl $audioUrl -Content $contentText -DurationMs $durationMs
                        }
                    }
                    if ($null -ne $segments -and $segments.Count -gt 0) {
                        $srcLabel = if ($usedLocalWhisper) { "Yerel RTX Whisper" } else { "Cloudflare Whisper" }
                        Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                            ok             = $true
                            audio_segments = $segments
                            count          = $segments.Count
                            message        = "$srcLabel ile $($segments.Count) cümle birebir senkronize edildi."
                        }
                    } else {
                        Send-JsonObject -Response $res -StatusCode 502 -Payload @{
                            ok      = $false
                            message = "Whisper senkronizasyonu yapılamadı. Yerel ses dosyasını veya Worker ayarlarını kontrol edin."
                        }
                    }
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/generate-image") {
                $body = Read-RequestBody $req
                $imgRes = Invoke-GeminiGenerateImage $body
                Send-Response -Response $res -StatusCode $imgRes.StatusCode -Body $imgRes.Body -ContentType "application/json; charset=utf-8"
            }
            elseif ($method -eq "POST" -and $path -eq "/api/ai/upload-image") {
                $body = Read-RequestBody $req
                # PowerShell 5.1 ConvertFrom-Json 2 MB sınırına takılmamak için id ve data_url alanlarını doğrudan ayıkla
                $rawId = "article-$([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())"
                if ($body -match '"id"\s*:\s*"([^"]+)"') {
                    $rawId = $Matches[1].Trim()
                }
                $safeId = [regex]::Replace($rawId.ToLowerInvariant(), '[^a-z0-9_-]+', '-').Trim('-')
                if ([string]::IsNullOrWhiteSpace($safeId)) { $safeId = "article-cover" }
                if ($body -match 'data:image/([a-zA-Z0-9+.-]+);base64,([A-Za-z0-9+/=]+)') {
                    $mimeSub = $Matches[1].ToLowerInvariant()
                    $b64 = $Matches[2]
                    $ext = if ($mimeSub -like "*png*") { ".png" } elseif ($mimeSub -like "*webp*") { ".webp" } else { ".jpg" }
                    $imgBytes = [Convert]::FromBase64String($b64)
                    if (-not (Test-Path $ContentImagesDir)) { New-Item -ItemType Directory -Path $ContentImagesDir -Force | Out-Null }
                    if (-not (Test-Path $RootImagesDir)) { New-Item -ItemType Directory -Path $RootImagesDir -Force | Out-Null }
                    $fileName = "$safeId$ext"
                    [System.IO.File]::WriteAllBytes((Join-Path $ContentImagesDir $fileName), $imgBytes)
                    [System.IO.File]::WriteAllBytes((Join-Path $RootImagesDir $fileName), $imgBytes)
                    $sizeKb = [int][math]::Round($imgBytes.Length / 1024.0)
                    Write-Host "[Kapak Yukle] Kaydedildi: $fileName ($sizeKb KB)" -ForegroundColor Green
                    Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                        ok                = $true
                        image_url         = "https://line-reader.pages.dev/images/$fileName"
                        local_preview_url = "/images/$fileName"
                        size_kb           = $sizeKb
                    }
                } else {
                    Send-JsonObject -Response $res -StatusCode 400 -Payload @{ ok = $false; message = "Geçersiz görsel formatı." }
                }
            }
            elseif ($method -eq "GET" -and $path.StartsWith("/images/")) {
                $rawName = [System.IO.Path]::GetFileName($req.Url.AbsolutePath)
                $safeName = [regex]::Replace($rawName, '[^a-zA-Z0-9._-]', '')
                $targetPath = Join-Path $ContentImagesDir $safeName
                if (-not (Test-Path $targetPath)) {
                    $targetPath = Join-Path $RootImagesDir $safeName
                }
                if (-not [string]::IsNullOrWhiteSpace($safeName) -and (Test-Path $targetPath)) {
                    $bytes = [System.IO.File]::ReadAllBytes($targetPath)
                    $res.StatusCode = 200
                    $res.ContentType = if ($safeName.EndsWith(".png")) { "image/png" } elseif ($safeName.EndsWith(".webp")) { "image/webp" } else { "image/jpeg" }
                    $res.Headers["Cache-Control"] = "no-store, no-cache, must-revalidate"
                    $res.ContentLength64 = $bytes.Length
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                    $res.OutputStream.Close()
                } else {
                    Send-JsonObject -Response $res -StatusCode 404 -Payload @{ ok = $false; error = "Görsel dosyası bulunamadı." }
                }
            }
            elseif ($method -eq "GET" -and $path.StartsWith("/audio/")) {
                $rawName = [System.IO.Path]::GetFileName($req.Url.AbsolutePath)
                $safeName = [regex]::Replace($rawName, '[^a-zA-Z0-9._-]', '')
                $targetPath = Join-Path $ContentAudioDir $safeName
                if (-not (Test-Path $targetPath)) {
                    $targetPath = Join-Path $RootAudioDir $safeName
                }
                if (-not [string]::IsNullOrWhiteSpace($safeName) -and (Test-Path $targetPath)) {
                    $bytes = [System.IO.File]::ReadAllBytes($targetPath)
                    $res.StatusCode = 200
                    $res.ContentType = if ($safeName.EndsWith(".mp3")) { "audio/mpeg" } else { "audio/mp4" }
                    $res.Headers["Cache-Control"] = "no-store, no-cache, must-revalidate"
                    $res.ContentLength64 = $bytes.Length
                    $res.OutputStream.Write($bytes, 0, $bytes.Length)
                    $res.OutputStream.Close()
                } else {
                    Send-JsonObject -Response $res -StatusCode 404 -Payload @{ ok = $false; error = "Ses dosyası bulunamadı." }
                }
            }
            elseif ($method -eq "POST" -and $path -eq "/api/shutdown") {
                Send-JsonObject -Response $res -StatusCode 200 -Payload @{
                    ok      = $true
                    message = "Panel kapatılıyor."
                }
                $running = $false
            }
            else {
                Send-JsonObject -Response $res -StatusCode 404 -Payload @{
                    ok    = $false
                    error = "Bulunamadı: $path"
                }
            }
        }
        catch {
            $errMsg = $_.Exception.Message
            Write-Host "[HATA] $method $path -> $errMsg" -ForegroundColor Red
            try {
                Send-JsonObject -Response $res -StatusCode 500 -Payload @{
                    ok    = $false
                    error = $errMsg
                }
            }
            catch {}
        }
    }
}
finally {
    if ($listener.IsListening) {
        $listener.Stop()
    }
    $listener.Close()
}
