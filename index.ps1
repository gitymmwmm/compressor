# Script parameters
$InputDir = ".\videos"
$OutputDir = ".\compressed"
$MaxParallelJobs = 5  # Number of files to process simultaneously (set to 1 for debugging)

# Debug: Show actual resolved paths
Write-Host "Debug: InputDir = $InputDir" -ForegroundColor DarkGray
Write-Host "Debug: OutputDir = $OutputDir" -ForegroundColor DarkGray
Write-Host "Debug: Resolved InputDir = $(Resolve-Path $InputDir -ErrorAction SilentlyContinue)" -ForegroundColor DarkGray
Write-Host "Debug: Resolved OutputDir = $(Resolve-Path $OutputDir -ErrorAction SilentlyContinue)" -ForegroundColor DarkGray

# Check ffmpeg availability
Write-Host "Checking ffmpeg availability..." -ForegroundColor Yellow
try {
    $null = Get-Command ffmpeg -ErrorAction Stop
    Write-Host "ffmpeg found" -ForegroundColor Green

    # Test ffmpeg functionality
    Write-Host "Testing ffmpeg functionality..." -ForegroundColor Yellow
    try {
        $testResult = & ffmpeg -version 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "ffmpeg test successful" -ForegroundColor Green
        } else {
            Write-Host "WARNING: ffmpeg test failed with exit code $LASTEXITCODE" -ForegroundColor Yellow
        }
    } catch {
        Write-Host "WARNING: Could not test ffmpeg: $($_.Exception.Message)" -ForegroundColor Yellow
    }
} catch {
    Write-Host "ERROR: ffmpeg not found in PATH. Please install ffmpeg and add it to PATH." -ForegroundColor Red
    exit 1
}

# Check hardware acceleration support
Write-Host "Detecting hardware acceleration..." -ForegroundColor Yellow
$hwAccel = @{
    "NVENC" = $false
    "Intel_QSV" = $false
    "AMD_AMF" = $false
}

# Check available encoders in ffmpeg
$encodersList = & ffmpeg -encoders 2>$null | Out-String

if ($encodersList -match "hevc_nvenc") {
    $hwAccel.NVENC = $true
    Write-Host "   NVIDIA NVENC: Available" -ForegroundColor Green
} else {
    Write-Host "   NVIDIA NVENC: Not available" -ForegroundColor DarkGray
}

if ($encodersList -match "hevc_qsv") {
    $hwAccel.Intel_QSV = $true
    Write-Host "   Intel QSV: Available" -ForegroundColor Green
} else {
    Write-Host "   Intel QSV: Not available" -ForegroundColor DarkGray
}

if ($encodersList -match "hevc_amf") {
    $hwAccel.AMD_AMF = $true
    Write-Host "   AMD AMF: Available" -ForegroundColor Green
} else {
    Write-Host "   AMD AMF: Not available" -ForegroundColor DarkGray
}

# Select best encoder - prioritize hardware acceleration
if ($hwAccel.NVENC) {
    $selectedEncoder = "hevc_nvenc"
    $encoderParams = @("-preset", "p7", "-rc", "vbr", "-cq", "28", "-b:v", "0", "-maxrate", "10M", "-gpu", "0", "-tune", "hq", "-multipass", "2")
    Write-Host "Using NVIDIA NVENC hardware acceleration (hevc_nvenc) - Maximum quality preset" -ForegroundColor Green
Write-Host "GPU acceleration: CUDA decoding + NVENC encoding" -ForegroundColor Cyan
} elseif ($hwAccel.Intel_QSV) {
    $selectedEncoder = "hevc_qsv"
    $encoderParams = @("-preset", "medium", "-global_quality", "28")
    Write-Host "Using Intel QSV hardware acceleration (hevc_qsv)" -ForegroundColor Green
    Write-Host "GPU acceleration: QSV decoding + QSV encoding" -ForegroundColor Cyan
} elseif ($hwAccel.AMD_AMF) {
    $selectedEncoder = "hevc_amf"
    $encoderParams = @("-quality", "speed", "-rc", "cqp", "-qp_i", "28", "-qp_p", "28")
    Write-Host "Using AMD AMF hardware acceleration (hevc_amf)" -ForegroundColor Green
    Write-Host "GPU acceleration: D3D11VA decoding + AMF encoding" -ForegroundColor Cyan
} else {
    # Fallback to CPU encoding
    $selectedEncoder = "libx265"
    $cpuCores = (Get-WmiObject -Class Win32_ComputerSystem).NumberOfLogicalProcessors
    $encoderParams = @("-preset", "fast", "-crf", "28", "-threads", $cpuCores)
    Write-Host "Using CPU encoding with $cpuCores threads (libx265) - No hardware acceleration available" -ForegroundColor Yellow
}

# Kill any existing ffmpeg processes
$ffmpegProcesses = Get-Process -Name "ffmpeg" -ErrorAction SilentlyContinue
if ($ffmpegProcesses.Count -gt 0) {
    Write-Host "Terminating $($ffmpegProcesses.Count) existing ffmpeg processes..." -ForegroundColor Yellow
    foreach ($proc in $ffmpegProcesses) {
        try {
            $proc.Kill()
            $proc.WaitForExit(5000)  # Wait up to 5 seconds
            Write-Host "   Terminated ffmpeg process (PID: $($proc.Id))" -ForegroundColor DarkRed
        } catch {
            Write-Host "   Could not terminate ffmpeg process (PID: $($proc.Id)): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }
    Start-Sleep -Seconds 1  # Give processes time to fully terminate
}

# Check input directory
if (-not (Test-Path $InputDir)) {
    Write-Host "ERROR: Input directory '$InputDir' not found" -ForegroundColor Red
    exit 1
}

# Create output directory
New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
Write-Host "Output directory: $OutputDir" -ForegroundColor Green
Write-Host "Debug: Output directory absolute path = $(Resolve-Path $OutputDir)" -ForegroundColor DarkGray

# Test ffmpeg with actual file paths
Write-Host "Testing ffmpeg with actual file paths..." -ForegroundColor Yellow
try {
    $testFile = Get-ChildItem $InputDir -Include *.mp4 -Recurse | Select-Object -First 1
    if ($testFile) {
        $testOutput = Join-Path (Resolve-Path $OutputDir) "test_output.mp4"
        Write-Host "   Test input: $($testFile.FullName)" -ForegroundColor DarkGray
        Write-Host "   Test output: $testOutput" -ForegroundColor DarkGray

        # Test if ffmpeg can read the input file
        $testResult = & ffmpeg -i $testFile.FullName -f null - 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Host "   Input file test: SUCCESS" -ForegroundColor Green
        } else {
            Write-Host "   Input file test: FAILED (exit code: $LASTEXITCODE)" -ForegroundColor Red
        }
    }
} catch {
    Write-Host "   File test failed: $($_.Exception.Message)" -ForegroundColor Red
}

# Clean up any leftover processing markers and incomplete files from previous interrupted sessions
$leftoverMarkers = Get-ChildItem $OutputDir -Filter "*.processing" -ErrorAction SilentlyContinue
if ($leftoverMarkers.Count -gt 0) {
    Write-Host "Cleaning up $($leftoverMarkers.Count) leftover processing markers..." -ForegroundColor Yellow
    foreach ($marker in $leftoverMarkers) {
        # Remove the processing marker
        Remove-Item $marker.FullName -Force -ErrorAction SilentlyContinue

        # Remove the corresponding incomplete video file if it exists
        $incompleteFile = $marker.FullName -replace '\.processing$', ''
        if (Test-Path $incompleteFile) {
            Remove-Item $incompleteFile -Force -ErrorAction SilentlyContinue
            Write-Host "   Removed incomplete file: $(Split-Path $incompleteFile -Leaf)" -ForegroundColor DarkRed
        }
    }
}

# Find video files
$files = Get-ChildItem $InputDir -Include *.mp4,*.mkv,*.avi,*.mov -Recurse
$total = $files.Count

if ($total -eq 0) {
    Write-Host "No video files found in directory '$InputDir'" -ForegroundColor Yellow
    exit 0
}

Write-Host "Found video files: $total" -ForegroundColor Green

# Filter out already compressed files and files being processed
$filesToProcess = @()
$skippedCount = 0
foreach ($file in $files) {
    # Use same name in compressed folder
    $outputPath = Join-Path $OutputDir $file.Name
    $tempMarker = "$outputPath.processing"

    if (Test-Path $outputPath) {
        $skippedCount++
        Write-Host "Skipping already compressed: $($file.Name)" -ForegroundColor DarkGray
    } elseif (Test-Path $tempMarker) {
        $skippedCount++
        Write-Host "Skipping file being processed: $($file.Name)" -ForegroundColor Yellow
    } else {
        $filesToProcess += $file
    }
}

$totalToProcess = $filesToProcess.Count
Write-Host "Files to process: $totalToProcess (skipped: $skippedCount)" -ForegroundColor Green

if ($totalToProcess -eq 0) {
    Write-Host "All files have already been processed!" -ForegroundColor Yellow
    exit 0
}

$count = 0
$errors = 0
$totalOrigSize = 0
$totalNewSize = 0

Write-Host "Using parallel processing with $MaxParallelJobs simultaneous jobs" -ForegroundColor Cyan

$runningJobs = @()

# Function to process completed jobs
function Process-CompletedJobs {
    param($runningJobsRef, $totalToProcess, [ref]$errors, [ref]$totalOrigSize, [ref]$totalNewSize)

    $completedJobs = @()
    foreach ($job in $runningJobsRef) {
        if ($job.Process.Job.State -eq "Completed") {
            $completedJobs += $job

            # Get the exit code from the job
            $exitCode = Receive-Job -Job $job.Process.Job -Keep
            $job.Process.ExitCode = $exitCode

            # Process completed job results
            if ($exitCode -eq 0) {
                try {
                    $origSize = [Math]::Round((Get-Item $job.InputFile).Length / 1MB, 2)
                    $newSize = [Math]::Round((Get-Item $job.OutputFile).Length / 1MB, 2)
                    $compression = [Math]::Round((1 - ($newSize / $origSize)) * 100, 1)

                    $totalOrigSize.Value += $origSize
                    $totalNewSize.Value += $newSize

                    Write-Host "[$($job.Index) of $totalToProcess] Completed: $($job.FileName) - $origSize MB -> $newSize MB ($compression%)" -ForegroundColor Green
                } catch {
                    Write-Host "[$($job.Index) of $totalToProcess] WARNING: Could not calculate compression for $($job.FileName)" -ForegroundColor Yellow
                }

                # Remove processing marker
                if (Test-Path $job.Marker) {
                    Remove-Item $job.Marker -Force -ErrorAction SilentlyContinue
                }
            } else {
                Write-Host "[$($job.Index) of $totalToProcess] ERROR: $($job.FileName) - ffmpeg exited with code $exitCode" -ForegroundColor Red
                $errors.Value++

                # Clean up on error
                if (Test-Path $job.Marker) {
                    Remove-Item $job.Marker -Force -ErrorAction SilentlyContinue
                }
                if (Test-Path $job.OutputFile) {
                    Remove-Item $job.OutputFile -Force -ErrorAction SilentlyContinue
                }
            }
        }
    }

    # Remove completed jobs from running list
    $runningJobsRef = $runningJobsRef | Where-Object { $_ -notin $completedJobs }
    return $runningJobsRef
}

foreach ($file in $filesToProcess) {
    $count++

    # Check if file still exists before processing
    if (-not (Test-Path $file.FullName)) {
        Write-Host "[$count of $totalToProcess] WARNING: File no longer exists: $($file.Name)" -ForegroundColor Yellow
        $errors++
        continue
    }

    # Use same filename in compressed folder - use absolute paths
    $output = Join-Path (Resolve-Path $OutputDir) $file.Name
    $tempMarker = "$output.processing"

    # Debug output paths
    Write-Host "   Debug: Input = $($file.FullName)" -ForegroundColor DarkGray
    Write-Host "   Debug: Output = $output" -ForegroundColor DarkGray

    # Wait for available slot if we've reached max parallel jobs
    while ($runningJobs.Count -ge $MaxParallelJobs) {
        $runningJobs = Process-CompletedJobs -runningJobsRef $runningJobs -totalToProcess $totalToProcess -errors ([ref]$errors) -totalOrigSize ([ref]$totalOrigSize) -totalNewSize ([ref]$totalNewSize)

        if ($runningJobs.Count -ge $MaxParallelJobs) {
            Start-Sleep -Milliseconds 100
        }
    }

    Write-Host "[$count of $totalToProcess] Starting: $($file.Name)" -ForegroundColor Cyan

    # Create processing marker
    try {
        New-Item -ItemType File -Path $tempMarker -Force | Out-Null
    } catch {
        Write-Host "   WARNING: Could not create processing marker" -ForegroundColor Yellow
    }

    # Execute compression asynchronously
    try {
        Write-Host "   Running ffmpeg..." -ForegroundColor Yellow -NoNewline

        # Run ffmpeg in background job with explicit paths
        $job = Start-Job -ScriptBlock {
            param($inputFile, $outputFile, $encoder, $encoderParams)

            # Build ffmpeg arguments with full GPU acceleration
            $ffmpegArgs = @()

            # Add GPU decoding for all encoders
            if ($encoder -eq "hevc_nvenc") {
                $ffmpegArgs += @("-hwaccel", "cuda", "-hwaccel_output_format", "cuda")
            } elseif ($encoder -eq "hevc_qsv") {
                $ffmpegArgs += @("-hwaccel", "qsv")
            } elseif ($encoder -eq "hevc_amf") {
                $ffmpegArgs += @("-hwaccel", "d3d11va")
            }

            $ffmpegArgs += @(
                "-i", $inputFile,
                "-c:v", $encoder
            ) + $encoderParams + @(
                "-c:a", "aac",
                "-b:a", "128k",
                "-loglevel", "info",
                "-stats",
                "-y", $outputFile
            )

            # Run ffmpeg and capture both stdout and stderr
            $output = & ffmpeg @ffmpegArgs 2>&1
            $exitCode = $LASTEXITCODE

            # If GPU encoding failed, try CPU fallback
            if ($exitCode -ne 0 -and ($encoder -eq "hevc_nvenc" -or $encoder -eq "hevc_qsv" -or $encoder -eq "hevc_amf")) {
                # Remove partial output file
                if (Test-Path $outputFile) {
                    Remove-Item $outputFile -Force -ErrorAction SilentlyContinue
                }

                # Try CPU encoding as fallback
                $cpuCores = (Get-WmiObject -Class Win32_ComputerSystem).NumberOfLogicalProcessors
                $cpuArgs = @(
                    "-i", $inputFile,
                    "-c:v", "libx265",
                    "-preset", "fast",
                    "-crf", "28",
                    "-threads", $cpuCores,
                    "-c:a", "aac",
                    "-b:a", "128k",
                    "-loglevel", "warning",
                    "-y", $outputFile
                )

                $output = & ffmpeg @cpuArgs 2>&1
                $exitCode = $LASTEXITCODE
            }

            return $exitCode
        } -ArgumentList $file.FullName, $output, $selectedEncoder, $encoderParams

        # Create a process-like object for compatibility
        $process = [PSCustomObject]@{
            Id = $job.Id
            HasExited = $false
            ExitCode = $null
            Job = $job
        }

        Write-Host " Done!" -ForegroundColor Green

        # Add to running jobs
        $jobInfo = @{
            Process = $process
            InputFile = $file.FullName
            OutputFile = $output
            FileName = $file.Name
            Marker = $tempMarker
            Index = $count
        }
        $runningJobs += $jobInfo
        Write-Host "   Process started (PID: $($process.Id))" -ForegroundColor DarkGreen

    } catch {
        Write-Host "   ERROR: Failed to start ffmpeg: $($_.Exception.Message)" -ForegroundColor Red
        $errors++

        # Clean up on error
        if (Test-Path $tempMarker) {
            Remove-Item $tempMarker -Force -ErrorAction SilentlyContinue
        }
    }
}

# Wait for all remaining jobs to complete
Write-Host "`nWaiting for remaining jobs to complete..." -ForegroundColor Yellow
$timeout = 300  # 5 minutes timeout
$startTime = Get-Date

while ($runningJobs.Count -gt 0) {
    $runningJobs = Process-CompletedJobs -runningJobsRef $runningJobs -totalToProcess $totalToProcess -errors ([ref]$errors) -totalOrigSize ([ref]$totalOrigSize) -totalNewSize ([ref]$totalNewSize)

    if ($runningJobs.Count -gt 0) {
        # Check for timeout
        if (((Get-Date) - $startTime).TotalSeconds -gt $timeout) {
            Write-Host "WARNING: Timeout reached, forcing cleanup of remaining jobs..." -ForegroundColor Red
            foreach ($job in $runningJobs) {
                if ($job.Process.Job) {
                    Stop-Job -Job $job.Process.Job -Force -ErrorAction SilentlyContinue
                    Remove-Job -Job $job.Process.Job -Force -ErrorAction SilentlyContinue
                }
                if (Test-Path $job.Marker) {
                    Remove-Item $job.Marker -Force -ErrorAction SilentlyContinue
                }
                $errors++
            }
            $runningJobs = @()
            break
        }

        Start-Sleep -Milliseconds 200
    }
}

# Clean up background jobs
foreach ($job in $runningJobs) {
    if ($job.Process.Job) {
        Remove-Job -Job $job.Process.Job -Force -ErrorAction SilentlyContinue
    }
}

# All processing completed
Write-Host "`nAll files processed!" -ForegroundColor Green

# Final statistics
Write-Host "`n=== SUMMARY ===" -ForegroundColor Yellow
Write-Host "Files found: $total"
Write-Host "Files skipped (already compressed): $skippedCount"
Write-Host "Files processed this session: $count"
Write-Host "Errors: $errors"
if ($totalOrigSize -gt 0) {
    $totalCompression = [Math]::Round((1 - ($totalNewSize / $totalOrigSize)) * 100, 1)
    Write-Host "Total size before: $totalOrigSize MB"
    Write-Host "Total size after: $totalNewSize MB"
    Write-Host "Total compression: $totalCompression%"
}

if ($errors -gt 0) {
    Write-Host "`nWARNING: Errors occurred during processing!" -ForegroundColor Red
    exit 1
} else {
    Write-Host "`nAll files processed successfully!" -ForegroundColor Green
}
