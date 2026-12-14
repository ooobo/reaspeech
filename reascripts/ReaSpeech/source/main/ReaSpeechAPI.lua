--[[

  ReaSpeechAPI.lua - ReaSpeech API client

  Uses local parakeet-transcribe executable for ASR transcription

]]--

ReaSpeechAPI = {
  executable_path = nil,
}

function ReaSpeechAPI:init(executable_path)
  Logging().init(self, 'ReaSpeechAPI')

  self.executable_path = self:find_executable(executable_path)

  if self.executable_path then
    self:log("Using executable: " .. self.executable_path)
  else
    self:log("ERROR: parakeet-transcribe executable not found!")
    self:log("Expected location: same directory as the script")
  end
end

function ReaSpeechAPI:ensure_executable(path)
  -- Only needed on Unix-like systems (macOS, Linux)
  -- ReaPack downloads files without execute permission
  if EnvUtil.is_windows() then
    return true
  end
  -- Use os.execute to chmod +x the file
  local result = os.execute('chmod +x "' .. path .. '"')
  return result == 0 or result == true
end

function ReaSpeechAPI:find_executable(custom_path)
  -- If custom path provided, use it
  if custom_path then
    return custom_path
  end

  -- Get the script directory
  local script_path = ({reaper.get_action_context()})[2]
  local script_dir = script_path:match("(.-)([^/\\]+)$")

  -- Determine platform-specific executable name
  local executable_name
  if EnvUtil.is_windows() then
    executable_name = "parakeet-transcribe.exe"
  elseif EnvUtil.is_mac() then
    executable_name = "parakeet-transcribe-macos"
  else
    executable_name = "parakeet-transcribe-linux"
  end

  -- Check in same directory as script (ReaPack install location)
  local executable_path = script_dir .. executable_name
  if reaper.file_exists(executable_path) then
    self:ensure_executable(executable_path)
    return executable_path
  end

  -- Check in REAPER Resources/Scripts/ReaSpeech/Speech Recognition/
  local sep = EnvUtil.is_windows() and "\\" or "/"
  local resources_path = reaper.GetResourcePath() .. sep
    .. "Scripts" .. sep .. "ReaSpeech" .. sep .. "Speech Recognition" .. sep
    .. executable_name
  if reaper.file_exists(resources_path) then
    self:log("Found executable in REAPER Resources: " .. resources_path)
    self:ensure_executable(resources_path)
    return resources_path
  end

  -- Not found
  self:log("Executable not found")
  return nil
end

function ReaSpeechAPI:quote_path(path)
  if EnvUtil.is_windows() then
    return '"' .. path .. '"'
  else
    return "'" .. path:gsub("'", "'\\''") .. "'"
  end
end

-- Execute transcription on an audio file
-- Returns a simple process object that can be polled for results
function ReaSpeechAPI:transcribe(audio_file, options)
  if not self.executable_path then
    if options.error_handler then
      options.error_handler("parakeet-transcribe executable not found")
    end
    return nil
  end

  local model = options.model or "nemo-parakeet-tdt-0.6b-v2"

  -- Create temp files for redirection and completion marker
  local stdout_file = Tempfile:name()
  local stderr_file = Tempfile:name()
  local marker_file = Tempfile:name()

  -- Build command
  local command_parts = {}

  table.insert(command_parts, self:quote_path(self.executable_path))
  table.insert(command_parts, self:quote_path(audio_file))

  if options.diarize_only then
    -- Speaker diarization alone: outputs {start, end, speaker} JSON lines.
    -- The ASR model is never loaded, so --model and --tokens don't apply.
    table.insert(command_parts, "--diarize-only")
    table.insert(command_parts, "--json")
  else
    -- Only add --model if it's not the default
    if model and model ~= "nemo-parakeet-tdt-0.6b-v2" then
      table.insert(command_parts, "--model")
      table.insert(command_parts, model)
    end

    -- Add JSON output flag
    table.insert(command_parts, "--json")

    -- Add token-level output
    table.insert(command_parts, "--tokens")

    -- Add diarization if enabled
    if options.diarize then
      table.insert(command_parts, "--diarize")
    end
  end

  -- Add completion marker argument
  table.insert(command_parts, "--completion-marker")
  table.insert(command_parts, self:quote_path(marker_file))

  local command = table.concat(command_parts, " ")

  -- Add shell redirection (via_tempfile handles shell execution)
  local cmd_with_redirect = command .. ' > "' .. stdout_file .. '" 2> "' .. stderr_file .. '"'

  -- The executable writes the marker itself, even on error. But if it exits
  -- before parsing its arguments (e.g. an older build that doesn't know a
  -- flag), nothing would ever write it and the job would wait forever, so the
  -- shell writes it too once the process has exited.
  local marker_fallback = 'echo done> "' .. marker_file .. '"'
  -- (The script file is written in text mode, so \n becomes \r\n on Windows.)
  cmd_with_redirect = cmd_with_redirect .. '\n' .. marker_fallback .. '\n'

  self:log("Executing: " .. command)

  -- Record start time
  local start_time = reaper.time_precise()

  -- Start background process using via_tempfile to ensure shell interpretation
  local result = ExecProcess.via_tempfile(cmd_with_redirect):background()

  if not result then
    if options.error_handler then
      options.error_handler("Unable to start background process")
    end
    return nil
  end

  -- Return a simple process object
  return {
    stdout_file = stdout_file,
    stderr_file = stderr_file,
    marker_file = marker_file,
    start_time = start_time,
    complete = false,
    error_msg = nil,
    segments = {},
    logger = self,

    ready = function(self)
      if self.complete then
        return true
      end

      if self.error_msg then
        return false
      end

      -- Check if completion marker file exists
      local f = io.open(self.marker_file, 'r')
      if f then
        f:close()

        -- Process complete!
        self.complete = true

        local end_time = reaper.time_precise()
        local elapsed = end_time - self.start_time

        self.logger:log(string.format("[TIMING] Lua wall-clock time: %.2fs", elapsed))

        -- Read stdout file
        f = io.open(self.stdout_file, 'r')
        if f then
          local line_num = 0
          for line in f:lines() do
            line_num = line_num + 1
            if line and line:match('^{') then
              local success, segment = pcall(function()
                return json.decode(line)
              end)
              if success and segment then
                table.insert(self.segments, segment)
              else
                self.logger:log("WARNING: Skipped malformed JSON on line " .. line_num
                  .. ": " .. line:sub(1, 100))
              end
            end
          end
          f:close()
          self.logger:log("Parsed " .. #self.segments .. " segments from output")
        end

        -- Check for errors in stderr
        f = io.open(self.stderr_file, 'r')
        if f then
          local content = f:read("*all")
          f:close()
          if content:match("ERROR:") then
            self.error_msg = content:match("ERROR: ([^\n]+)")
            self.logger:log("ERROR: " .. self.error_msg)
          elseif content:match("unexpected argument") then
            -- Argument parsing failed before the executable could report
            -- an error of its own: it is older than the flags we passed.
            self.error_msg = "parakeet-transcribe is too old for this feature, "
              .. "please update ReaSpeech: "
              .. (content:match("error: ([^\n]+)") or "unexpected argument")
            self.logger:log("ERROR: " .. self.error_msg)
          end
        end

        -- Clean up temp files
        Tempfile:remove(self.stdout_file)
        Tempfile:remove(self.stderr_file)
        Tempfile:remove(self.marker_file)

        return not self.error_msg
      end

      return false
    end,

    error = function(self)
      return self.error_msg
    end,

    result = function(self)
      if not self.complete then
        return nil
      end
      return { segments = self.segments }
    end,

    progress = function(self)
      if self.complete then
        return 100
      end
      return 50
    end
  }
end
