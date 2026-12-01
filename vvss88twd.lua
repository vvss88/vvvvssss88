local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Players = game:GetService("Players")
local HttpService = game:GetService("HttpService")
local RunService = game:GetService("RunService")
local LocalPlayer = Players.LocalPlayer

local Remotes = ReplicatedStorage:WaitForChild("Remotes")
local RemoteFunctions = Remotes:WaitForChild("Functions")
local RemoteEvents = Remotes:WaitForChild("Events")
-- 大厅缺对象，先给空壳
local GameConfig = workspace:FindFirstChild("GameConfig")
local SharedTowerData = ReplicatedStorage:FindFirstChild("SharedTowerData")
if not SharedTowerData then
    SharedTowerData = Instance.new("Folder")   -- 空壳：扫描结果为空，不会报错
end
local RequestTowerAbility = RemoteFunctions:FindFirstChild("RequestTowerAbility")

local function GetGameConfig()
    if GameConfig and GameConfig.Parent then
        return GameConfig
    end
    GameConfig = workspace:FindFirstChild("GameConfig") or GameConfig
    return GameConfig
end

local function AttachLobbyObjects()
    GetGameConfig()
    if not SharedTowerData.Parent then
        local real = ReplicatedStorage:FindFirstChild("SharedTowerData")
        if real then SharedTowerData = real end
    end
    if not RequestTowerAbility then
        RequestTowerAbility = RemoteFunctions:FindFirstChild("RequestTowerAbility")
    end
end

local MacroFolder = "TWD_Macros"

if not isfolder(MacroFolder) then
    makefolder(MacroFolder)
end

local ConfigFile = MacroFolder .. "/twd_config.json"

local SCAN_INTERVAL = 0.25
local SCAN_HALF = SCAN_INTERVAL / 2

local previousState = getgenv().UnifiedMacroState
if previousState then
    previousState.running = false
end

if getgenv().UnifiedMacroHeartbeat then
    pcall(function()
        getgenv().UnifiedMacroHeartbeat:Disconnect()
    end)
end

local State = {
    running = true,
    loopEnabled = true,
    autoSkipVote = false,
    autoRejoinEnabled = false,
    macroRunning = false,
    manualStartInProgress = false,
    selectedMacroName = nil,
    recordName = "未命名",
    placedTowerIds = {},
    towerIndex = {},
    ignoredMatchEndedAt = nil,
    fallbackClockOrigin = workspace:GetServerTimeNow(),
    previousMatchStartedAt = workspace:GetAttribute("MatchStartedAt"),
    autoStartedThisMatch = false,
}

getgenv().UnifiedMacroState = State

-- 断掉上次的连接
local previousConnections = getgenv().TwdExtraConnections
if previousConnections then
    for _, c in ipairs(previousConnections) do
        pcall(function() c:Disconnect() end)
    end
end
local ExtraConnections = {}
getgenv().TwdExtraConnections = ExtraConnections

local function TrackConnection(c)
    if c then table.insert(ExtraConnections, c) end
    return c
end

local Recorder
local TowerTracker

local LogParagraph = nil
local logHistory = {}

local function PushLog(message)
    local timestamp = DateTime.now():FormatLocalTime("HH:mm:ss", "zh-cn")
    table.insert(logHistory, 1, timestamp .. "  " .. tostring(message))

    while #logHistory > 14 do
        table.remove(logHistory)
    end

    if LogParagraph then
        LogParagraph:Set({ Title = "最近日志", Content = table.concat(logHistory, "\n") })
    end
end

-- 技能映射
local AbilityMapFile = MacroFolder .. "/twd_ability_map.json"
local AbilityByTower = {}

local function SaveAbilityMap()
    local ok, json = pcall(function() return HttpService:JSONEncode(AbilityByTower) end)
    if ok then pcall(writefile, AbilityMapFile, json) end
end

local function LoadAbilityMap()
    local ok, content = pcall(readfile, AbilityMapFile)
    if not ok or not content then return end
    local ok2, data = pcall(function() return HttpService:JSONDecode(content) end)
    if ok2 and type(data) == "table" then
        for k, v in pairs(data) do
            if type(k) == "string" and type(v) == "string" then AbilityByTower[k] = v end
        end
    end
end

local function LearnAbility(uniqueId, abilityName)
    if not uniqueId or not abilityName then return end
    local towerConfig = SharedTowerData:FindFirstChild(uniqueId)
    local towerName = towerConfig and towerConfig:GetAttribute("TowerName")
    if not towerName then return end
    abilityName = tostring(abilityName)
    if AbilityByTower[towerName] == abilityName then return end
    AbilityByTower[towerName] = abilityName
    SaveAbilityMap()
    PushLog("记住技能: " .. tostring(towerName) .. " -> " .. abilityName)
end

LoadAbilityMap()

local function RoundTime(t)
    t = t or 0
    return math.floor(t * 100 + 0.5) / 100
end

function State:GetWave()
    local gameConfig = GetGameConfig()
    local waveValue = gameConfig and gameConfig:FindFirstChild("Wave")
    if waveValue then
        return waveValue.Value
    end
    return 0
end

function State:GetClockOrigin()
    local matchStartedAt = workspace:GetAttribute("MatchStartedAt")
    if typeof(matchStartedAt) == "number" then
        return matchStartedAt
    end
    return self.fallbackClockOrigin
end

function State:GetClock()
    return math.max(workspace:GetServerTimeNow() - self:GetClockOrigin(), 0)
end

function State:IsMatchOver()
    local matchEndedAt = workspace:GetAttribute("MatchEndedAt")
    if typeof(matchEndedAt) == "number" and matchEndedAt ~= self.ignoredMatchEndedAt then
        return true
    end
    local gameConfig = GetGameConfig()
    local baseHealth = gameConfig and gameConfig:FindFirstChild("BaseHealth")
    if baseHealth and baseHealth.Value <= 0 then
        return true
    end
    return false
end

function State:IsReadyVoting()
    return workspace:GetAttribute("ReadyVoting") == true
end

function State:RegisterTower(uniqueId)
    if typeof(uniqueId) ~= "string" then return end
    if self.towerIndex[uniqueId] then return end
    table.insert(self.placedTowerIds, uniqueId)
    self.towerIndex[uniqueId] = #self.placedTowerIds
end

function State:IndexOfTower(uniqueId)
    return self.towerIndex[uniqueId]
end

function State:ResolveTowerId(towerIndex)
    return self.placedTowerIds[towerIndex]
end

function State:ClearTowers()
    table.clear(self.placedTowerIds)
    table.clear(self.towerIndex)
end

function State:ResetMatchTracking()
    self:ClearTowers()
    self.ignoredMatchEndedAt = workspace:GetAttribute("MatchEndedAt")
end

function State:RefreshMatchOrigin()
    local matchStartedAt = workspace:GetAttribute("MatchStartedAt")
    local changed = false
    if typeof(matchStartedAt) == "number" and matchStartedAt ~= self.previousMatchStartedAt then
        self.previousMatchStartedAt = matchStartedAt
        self.ignoredMatchEndedAt = workspace:GetAttribute("MatchEndedAt")
        self.autoStartedThisMatch = false
        changed = true
    end
    return changed
end
local UnifiedMacroApi = {}
getgenv().UnifiedMacroApi = UnifiedMacroApi

function UnifiedMacroApi:Loadout(towerNames)
    self.loadout = towerNames
end

function UnifiedMacroApi:Map(mapName, difficultyName)
    self.mapName = mapName
    self.difficultyName = difficultyName
end

function UnifiedMacroApi:Start()
    State.running = true
    State:ResetMatchTracking()
    self.startTime = State:GetClock()
end

function UnifiedMacroApi:StopAll()
    State.running = false
    State.macroRunning = false
end

function UnifiedMacroApi:WaitForTime(targetTime, targetWave)
    local startWait = os.time()
    local hasTime = (targetTime or 0) > 0
    local hasWave = (targetWave or 0) > 0
    while State.running do
        if State:IsMatchOver() then return false end
        local clockOk = not hasTime or State:GetClock() >= targetTime
        local waveOk = not hasWave or State:GetWave() >= targetWave
        if clockOk and waveOk then return true end
        if hasTime and State:GetClock() >= targetTime + 10 then return true end
        if os.time() - startWait > 300 then
            PushLog(string.format("WaitForTime 超时: time=%s wave=%s", tostring(targetTime), tostring(targetWave)))
            return false
        end
        RunService.Heartbeat:Wait()
    end
    return false
end

function UnifiedMacroApi:WaitForMatchEnd()
    while State.running and not State:IsMatchOver() do
        RunService.Heartbeat:Wait()
    end
end

function UnifiedMacroApi:WaitForNextMatch()
    local deadline = os.time() + 1800
    local lastReadyAt = 0
    while State.running and os.time() < deadline do
        if State:GetWave() >= 1 and not State:IsMatchOver() then return true end
        if State:IsReadyVoting() and os.time() - lastReadyAt > 3 then
            lastReadyAt = os.time()
            pcall(function() RemoteEvents.ReadyUp:FireServer() end)
        end
        RunService.Heartbeat:Wait()
    end
    return false
end

function UnifiedMacroApi:WaitWave(wave, targetTime, targetWave)
    return self:WaitForTime(targetTime or 0, targetWave or wave)
end

function UnifiedMacroApi:ResolveId(towerOrId)
    if type(towerOrId) == "string" then
        return towerOrId
    end
    return State:ResolveTowerId(towerOrId)
end
function UnifiedMacroApi:Place(towerName, position, rotation, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return nil end

    local maxRetries = 3
    for attempt = 1, maxRetries do
        if not State.running then return nil end

        local requestId = HttpService:GenerateGUID(false)
        local requestTime = workspace:GetServerTimeNow()

        local success, result = pcall(function()
            return RemoteFunctions.RequestPlacement:InvokeServer(
                towerName, position, rotation or 0, requestId, requestTime
            )
        end)

        if success and typeof(result) == "string" then
            local valid = false
            local deadline = tick() + 1
            repeat
                if SharedTowerData:FindFirstChild(result) then valid = true break end
                RunService.Heartbeat:Wait()
            until tick() > deadline

            if not valid then
                task.wait(0.5)
                if SharedTowerData:FindFirstChild(result) then valid = true end
            end

            if valid then
                State:RegisterTower(result)
                if attempt > 1 then
                    PushLog("放置成功(重试" .. attempt .. "次): " .. tostring(towerName))
                end
                return result
            else
                PushLog("放置返回无效ID或同步超时: " .. tostring(result))
            end
        end

        if attempt == maxRetries then
            PushLog("放置彻底失败(已重试3次): " .. tostring(towerName) .. " (" .. tostring(result) .. ")")
        else
            local msg = tostring(result):lower()
            local waitTime = 1.5
            if msg:find("money") or msg:find("gold") or msg:find("insufficient") then
                waitTime = 3
            end
            PushLog("放置失败, 等待" .. waitTime .. "秒重试 (" .. attempt .. "/3): " .. tostring(towerName))
            task.wait(waitTime)
        end
    end

    return nil
end
function UnifiedMacroApi:Upgrade(towerOrId, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    local uniqueId = self:ResolveId(towerOrId)
    if not uniqueId then
        PushLog("升级失败: 找不到塔 " .. tostring(towerOrId))
        return false
    end

    local maxRetries = 3
    for attempt = 1, maxRetries do
        if not State.running then return false end

        if not SharedTowerData:FindFirstChild(uniqueId) then
            PushLog("升级失败: 塔已不存在 " .. tostring(towerOrId))
            return false
        end

        local success, upgraded, failureMessage = pcall(function()
            return RemoteFunctions.RequestTowerUpgrade:InvokeServer(uniqueId)
        end)

        if success and upgraded then
            if attempt > 1 then
                PushLog("升级成功(重试" .. attempt .. "次): 塔 " .. tostring(towerOrId))
            end
            return true
        end

        if attempt == maxRetries then
            PushLog("升级彻底失败(已重试3次): 塔 " .. tostring(towerOrId) .. " (" .. tostring(failureMessage or upgraded) .. ")")
        else
            local msg = tostring(failureMessage or upgraded):lower()
            local waitTime = 1.5
            if msg:find("money") or msg:find("gold") or msg:find("insufficient") then
                waitTime = 3
            end
            PushLog("升级失败, 等待" .. waitTime .. "秒重试 (" .. attempt .. "/3): 塔 " .. tostring(towerOrId))
            task.wait(waitTime)
        end
    end
    return false
end

function UnifiedMacroApi:Sell(towerOrId, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    local uniqueId = self:ResolveId(towerOrId)
    if not uniqueId then
        PushLog("出售失败: 找不到塔 " .. tostring(towerOrId))
        return false
    end
    if not SharedTowerData:FindFirstChild(uniqueId) then
        PushLog("出售失败: 塔已不存在 " .. tostring(towerOrId))
        return false
    end
    local success, failureMessage = pcall(function()
        return RemoteFunctions.RequestTowerSell:InvokeServer(uniqueId)
    end)
    if success and (failureMessage == nil or failureMessage == true) then return true end
    PushLog("出售失败: " .. tostring(failureMessage))
    return false
end
function UnifiedMacroApi:SetTarget(towerOrId, targetMode, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    local uniqueId = self:ResolveId(towerOrId)
    if not uniqueId then
        PushLog("切换优先级失败: 找不到塔 " .. tostring(towerOrId))
        return false
    end
    local towerConfig = SharedTowerData:FindFirstChild(uniqueId)
    if not towerConfig then
        PushLog("切换优先级失败: 塔已不存在 " .. tostring(towerOrId))
        return false
    end
    if towerConfig:GetAttribute("Targetting") == targetMode then return true end

    for _ = 1, 12 do
        pcall(function() RemoteFunctions.RequestTargettingChange:InvokeServer(uniqueId) end)
        local deadline = tick() + 0.25
        repeat
            RunService.Heartbeat:Wait()
        until towerConfig:GetAttribute("Targetting") == targetMode or tick() > deadline

        if towerConfig:GetAttribute("Targetting") == targetMode then return true end
    end
    PushLog("切换优先级失败: " .. tostring(targetMode))
    return false
end

function UnifiedMacroApi:Skill(towerOrId, abilityName, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    local uniqueId = self:ResolveId(towerOrId)
    if not uniqueId then
        PushLog("技能失败: 找不到塔 " .. tostring(towerOrId))
        return false
    end
    if not abilityName or abilityName == "" then
        PushLog("技能失败: 缺少技能名")
        return false
    end
    if not RequestTowerAbility then
        PushLog("技能失败: 找不到 RequestTowerAbility")
        return false
    end
    local ok, result = pcall(function() return RequestTowerAbility:InvokeServer(uniqueId, abilityName) end)
    if ok then
        LearnAbility(uniqueId, abilityName)
        return true
    end
    PushLog("技能失败: " .. tostring(result))
    return false
end

function UnifiedMacroApi:Ready(targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    return pcall(function() RemoteEvents.ReadyUp:FireServer() end)
end

function UnifiedMacroApi:Skip(targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    State.autoSkipVote = true
    return true
end

function UnifiedMacroApi:Speed(speedValue, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    return pcall(function() RemoteEvents.SpeedToggle:FireServer(speedValue) end)
end

function UnifiedMacroApi:Vote(difficultyName, targetTime, targetWave)
    if not self:WaitForTime(targetTime, targetWave) then return false end
    return pcall(function() RemoteEvents.CastDifficultyVote:FireServer(difficultyName) end)
end

function UnifiedMacroApi:Rejoin()
    pcall(function() RemoteEvents.ResultsAction:FireServer("Rejoin") end)
end

function UnifiedMacroApi:Loop(body)
    State.macroRunning = true
    while State.running do
        self:Start()
        local success, runtimeError = pcall(body)
        if not success then PushLog("宏执行出错: " .. tostring(runtimeError)) end
        if not State.loopEnabled then break end
        self:WaitForMatchEnd()
        if not State.running then break end
        task.wait(2)
        if not self:WaitForNextMatch() then break end
        task.wait(1)
    end
    State.macroRunning = false
end
     Recorder = {
    recording = false,
    macroName = "未命名",
    actions = {},
    towerNames = {},
    nameCounters = {},
    idToName = {},
    lastRecordedWave = 0,
    mapName = nil,
    difficultyName = nil,
}

function Recorder:GetCustomName(uniqueId, towerName)
    if self.idToName[uniqueId] then
        return self.idToName[uniqueId]
    end

    self.nameCounters[towerName] = (self.nameCounters[towerName] or 0) + 1
    local customName = string.format("%s_%d", towerName, self.nameCounters[towerName])
    self.idToName[uniqueId] = customName
    return customName
end

function Recorder:RecordPlacement(uniqueId, towerName, towerCFrame, towerLevel, targetTime)
    if not towerName or typeof(towerCFrame) ~= "CFrame" then return false end
    local customName = self:GetCustomName(uniqueId, towerName)
    local position = towerCFrame.Position
    local _, yaw, _ = towerCFrame:ToOrientation()
    local quarterTurn = math.round(math.deg(yaw) / 90) * 90
    quarterTurn = quarterTurn % 360
    if quarterTurn > 180 then quarterTurn = quarterTurn - 360 end

    table.insert(self.actions, {
        action = "Place", name = customName, towerName = towerName,
        pos = { x = position.X, y = position.Y, z = position.Z },
        rot = quarterTurn, rotRaw = math.deg(yaw),
        level = towerLevel or 1,
        time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave()
    })

    if not table.find(self.towerNames, towerName) then
        table.insert(self.towerNames, towerName)
    end
    return true
end

function Recorder:RecordUpgrade(uniqueId, targetTime)
    local customName = self.idToName[uniqueId]
    if not customName then PushLog("录制升级丢失: 未找到别名 " .. tostring(uniqueId)); return false end
    table.insert(self.actions, { action = "Upgrade", target = customName, time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave() })
    return true
end

function Recorder:RecordSell(uniqueId, targetTime)
    local customName = self.idToName[uniqueId]
    if not customName then return false end
    table.insert(self.actions, { action = "Sell", target = customName, time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave() })
    return true
end

function Recorder:RecordTargetting(uniqueId, targetMode, targetTime)
    local customName = self.idToName[uniqueId]
    if not customName or not targetMode then PushLog("录制切目标丢失: " .. tostring(uniqueId) .. " / " .. tostring(targetMode)); return false end
    table.insert(self.actions, { action = "SetTarget", target = customName, targetMode = tostring(targetMode), time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave() })
    return true
end
function Recorder:RecordSkill(uniqueId, abilityName, targetTime)
    if not uniqueId or not abilityName then return false end
    LearnAbility(uniqueId, abilityName)
    local customName = self.idToName[uniqueId]
    if not customName then
        local towerConfig = SharedTowerData:FindFirstChild(uniqueId)
        local towerName = towerConfig and towerConfig:GetAttribute("TowerName")
        PushLog("技能未录制: 塔 " .. tostring(towerName or uniqueId) .. " 不是本次录制放置的")
        return false
    end
    table.insert(self.actions, {
        action = "Skill", target = customName, ability = tostring(abilityName),
        time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave(),
    })
    PushLog("录制技能: " .. customName .. " / " .. tostring(abilityName))
    return true
end

function Recorder:RecordReady(targetTime)
    table.insert(self.actions, { action = "Ready", time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave() })
end

function Recorder:RecordSpeed(speedValue, targetTime)
    table.insert(self.actions, { action = "Speed", speedValue = speedValue, time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave() })
end

function Recorder:RecordVote(difficultyName, targetTime)
    table.insert(self.actions, { action = "Vote", difficultyName = tostring(difficultyName), time = RoundTime(targetTime or State:GetClock()), wave = State:GetWave() })
end

function Recorder:RecordWave(wave, targetTime)
    if not wave or wave < 1 then return end
    table.insert(self.actions, { action = "WaitWave", wave = wave, time = RoundTime(targetTime or State:GetClock()) })
end

function Recorder:SanitizeName(macroName) return (tostring(macroName):gsub("[\\/:*?\"<>|]", "_")) end

-- 技能捕获
-- 常开
local previousCapture = getgenv().TwdSkillCaptureHook
if previousCapture then
    pcall(function()
        setreadonly(previousCapture.mt, false)
        previousCapture.mt.__namecall = previousCapture.old
        setreadonly(previousCapture.mt, true)
    end)
    getgenv().TwdSkillCaptureHook = nil
end

local SkillCapture = { active = false }
local SkillLearner = { active = false, timer = nil }
local RefreshSkillCapture

function SkillCapture:Start()
    if self.active then return end
    if not getrawmetatable or not setreadonly then return end
    local ok, err = pcall(function()
        local mt = getrawmetatable(game)
        if not mt then error("无 metatable") end
        local old = mt.__namecall
        if not old then error("无 __namecall") end
        local function handler(selfObj, ...)
            if getnamecallmethod() == "InvokeServer" then
                local okName, name = pcall(function() return selfObj.Name end)
                if okName and name == "RequestTowerAbility" and not State.macroRunning then
                    local args = { ... }
                    pcall(function()
                        local isOurs = false
                        if checkcaller then isOurs = checkcaller() end
                        if isOurs then return end
                        if Recorder.recording then
                            Recorder:RecordSkill(args[1], args[2])
                        else
                            LearnAbility(args[1], args[2])
                            if SkillLearner.active then
                                SkillLearner.active = false
                                if SkillLearner.timer then
                                    pcall(task.cancel, SkillLearner.timer)
                                    SkillLearner.timer = nil
                                end
                                RefreshSkillCapture()
                                PushLog("学习技能: 已学会，捕获已关闭")
                            end
                        end
                    end)
                end
            end
            return old(selfObj, ...)
        end
        setreadonly(mt, false)
        if newcclosure then
            mt.__namecall = newcclosure(handler)
        else
            mt.__namecall = handler
        end
        setreadonly(mt, true)
        self.mt = mt
        self.oldNamecall = old
        getgenv().TwdSkillCaptureHook = { mt = mt, old = old }
    end)
    self.active = ok and true or false
    if not self.active then PushLog("技能捕获未启用: " .. tostring(err)) end
end

function SkillCapture:Stop()
    if not self.active or not self.mt then
        self.active = false
        return
    end
    pcall(function()
        setreadonly(self.mt, false)
        self.mt.__namecall = self.oldNamecall
        setreadonly(self.mt, true)
    end)
    self.active = false
    self.mt = nil
    self.oldNamecall = nil
    getgenv().TwdSkillCaptureHook = nil
end

RefreshSkillCapture = function()
    if Recorder.recording or SkillLearner.active then
        SkillCapture:Start()
    else
        SkillCapture:Stop()
    end
end

-- 只在学习/录制时挂钩
local function StartSkillLearning(seconds)
    SkillLearner.active = true
    RefreshSkillCapture()
    PushLog("学习技能: 现在手动按一次某座塔的技能（" .. tostring(seconds or 60) .. " 秒内）")
    if SkillLearner.timer then pcall(task.cancel, SkillLearner.timer) end
    SkillLearner.timer = task.delay(seconds or 60, function()
        SkillLearner.active = false
        SkillLearner.timer = nil
        RefreshSkillCapture()
        if not Recorder.recording then PushLog("学习技能: 等待超时，捕获已关闭") end
    end)
end

RefreshSkillCapture()

function Recorder:Start(macroName)
    if State.macroRunning then PushLog("回放进行中，请先停止回放再开始录制"); return false end
    self.macroName = self:SanitizeName(macroName)
    self.actions = {}; self.towerNames = {}; self.nameCounters = {}; self.idToName = {}
    self.recording = true; self.lastRecordedWave = 0
    self.mapName = tostring(workspace:GetAttribute("Map") or "未知")
    self.difficultyName = tostring(workspace:GetAttribute("Difficulty") or "未知")

    State:ClearTowers()
    if TowerTracker then TowerTracker:Reset() end

    local initSpeed = tonumber(workspace:GetAttribute("GameSpeed")) or 1
    self:RecordSpeed(initSpeed)
    if TowerTracker then TowerTracker.gameSpeed = initSpeed end
    PushLog("开始录制: " .. self.macroName)
    RefreshSkillCapture()
    return true
end

function Recorder:Stop()
    if not self.recording then return nil end
    self.recording = false
    RefreshSkillCapture()
    local currentWave = State:GetWave()
    if currentWave > (self.lastRecordedWave or 0) then
        self:RecordWave(currentWave)
    end

    local saveData = { map = self.mapName or "未知", difficulty = self.difficultyName or "未知", loadout = self.towerNames, actions = self.actions }
    local path = MacroFolder .. "/" .. self.macroName .. ".json"
    local success, jsonString = pcall(function() return HttpService:JSONEncode(saveData) end)
    if not success then PushLog("JSON生成失败: " .. tostring(jsonString)); return nil end

    local writeSuccess, writeError = pcall(function() writefile(path, jsonString) end)
    if not writeSuccess then PushLog("保存失败: " .. tostring(writeError)); return nil end
    PushLog("录制完成(JSON): " .. path .. " (" .. #self.actions .. " 条动作)")
    return path
end

local ConfigFileNames = {
    ["twd_config.json"] = true,
    ["twd_autovote_config.json"] = true,
    ["twd_aux_config.json"] = true,
    ["twd_ability_map.json"] = true,
    ["twd_gfx_config.json"] = true,
}

local function ListMacroFiles()
    local macroFiles = {}
    local success, files = pcall(function() return listfiles(MacroFolder) end)
    if not success or not files then return macroFiles end
    for _, path in ipairs(files) do
        if path:sub(-4) == ".txt" or path:sub(-5) == ".json" then
            local fileName = path:match("([^\\/]+)$") or path
            if not ConfigFileNames[fileName:lower()] then
                table.insert(macroFiles, fileName)
            end
        end
    end
    table.sort(macroFiles)
    return macroFiles
end

TowerTracker = { knownTowers = {}, readyVotes = nil, gameSpeed = nil, difficulty = nil, failedPlacementLog = {} }

function TowerTracker:BuildSnapshot()
    local snapshot = {}
    for _, towerConfig in ipairs(SharedTowerData:GetChildren()) do
        if towerConfig:GetAttribute("Owner") == LocalPlayer.Name then
            snapshot[towerConfig.Name] = {
                towerName = towerConfig:GetAttribute("TowerName"),
                level = towerConfig:GetAttribute("Level") or 0,
                targetting = towerConfig:GetAttribute("Targetting"),
                cframe = towerConfig:GetAttribute("CFrame"),
            }
        end
    end
    return snapshot
end

function TowerTracker:IsRecordingActive() return Recorder.recording and not State.macroRunning end

function TowerTracker:ScanTowers()
    local snapshot = self:BuildSnapshot()
    local previousSnapshot = self.knownTowers
    self.knownTowers = {}
    local matchActive = not State:IsMatchOver()
    local now = math.max(0, State:GetClock() - SCAN_HALF)

    for uniqueId, tower in pairs(snapshot) do
        local previousTower = previousSnapshot[uniqueId]
        if not previousTower then
            State:RegisterTower(uniqueId)
            if self:IsRecordingActive() then
                local success = Recorder:RecordPlacement(uniqueId, tower.towerName, tower.cframe, tower.level, now)
                if success then
                    self.failedPlacementLog[uniqueId] = nil
                    local currentLevel = math.max(tower.level or 0, 1)
                    local step = 0
                    for lvl = 2, currentLevel do Recorder:RecordUpgrade(uniqueId, now + step * 0.1); step = step + 1 end
                    if tower.targetting then Recorder:RecordTargetting(uniqueId, tower.targetting, now + step * 0.1) end
                    self.knownTowers[uniqueId] = tower
                else
                    local lastLog = self.failedPlacementLog[uniqueId]
                    if not lastLog or now - lastLog > 2 then self.failedPlacementLog[uniqueId] = now; PushLog("塔放置数据未就绪，下一轮重试...") end
                end
            else
                self.knownTowers[uniqueId] = tower
            end
        else
            if tower.level > previousTower.level then
                local step = 0
                for _ = previousTower.level + 1, tower.level do
                    if self:IsRecordingActive() then Recorder:RecordUpgrade(uniqueId, now + step * 0.1) end
                    step = step + 1
                end
            end
            if tower.targetting and tower.targetting ~= previousTower.targetting then
                if self:IsRecordingActive() then Recorder:RecordTargetting(uniqueId, tower.targetting, now) end
            end
            self.knownTowers[uniqueId] = tower
        end
    end

    for uniqueId, oldTower in pairs(previousSnapshot) do
        if not snapshot[uniqueId] then
            if matchActive and self:IsRecordingActive() then Recorder:RecordSell(uniqueId, now) end
        end
    end
end
function TowerTracker:ScanEnvironment()
    local now = math.max(0, State:GetClock() - SCAN_HALF)
    local currentWave = State:GetWave()
    if currentWave > (Recorder.lastRecordedWave or 0) then
        if self:IsRecordingActive() then
            for w = (Recorder.lastRecordedWave or 0) + 1, currentWave do Recorder:RecordWave(w, now) end
        end
        Recorder.lastRecordedWave = currentWave
    end

    local readyVotes = tonumber(workspace:GetAttribute("ReadyVotes")) or 0
    if self.readyVotes == nil then self.readyVotes = readyVotes
    elseif readyVotes ~= self.readyVotes then
        if readyVotes > self.readyVotes and State:IsReadyVoting() and self:IsRecordingActive() then Recorder:RecordReady(now) end
        self.readyVotes = readyVotes
    end

    local gameSpeed = tonumber(workspace:GetAttribute("GameSpeed")) or 1
    if self.gameSpeed == nil then self.gameSpeed = gameSpeed
    elseif gameSpeed ~= self.gameSpeed then
        if self:IsRecordingActive() then Recorder:RecordSpeed(gameSpeed, now) end
        self.gameSpeed = gameSpeed
    end

    local difficulty = workspace:GetAttribute("Difficulty")
    if self.difficulty == nil then self.difficulty = difficulty
    elseif difficulty ~= self.difficulty then
        if self:IsRecordingActive() and typeof(difficulty) == "string" then Recorder:RecordVote(difficulty, now) end
        self.difficulty = difficulty
    end
end

function TowerTracker:Reset()
    self.knownTowers = {}; self.readyVotes = nil; self.gameSpeed = nil; self.difficulty = nil; self.failedPlacementLog = {}
    if Recorder then Recorder.lastRecordedWave = 0 end
end

local function LoadConfig()
    local success, content = pcall(readfile, ConfigFile)
    if success and content then
        local decodeSuccess, data = pcall(HttpService.JSONDecode, HttpService, content)
        if decodeSuccess and data then return data end
    end
    return {}
end

local AutoJoin

local function SaveConfig()
    local roundTarget = nil
    if AutoJoin and AutoJoin.roundTarget ~= nil then
        roundTarget = (AutoJoin.roundTarget == math.huge) and -1 or AutoJoin.roundTarget
    end
    local data = {
        selectedMacroName = State.selectedMacroName,
        loopEnabled = State.loopEnabled,
        autoSkipVote = State.autoSkipVote,
        autoRejoinEnabled = State.autoRejoinEnabled,
        recordName = State.recordName,
        roundMode = AutoJoin and AutoJoin.roundMode or nil,
        roundTarget = roundTarget,
        roundDone = AutoJoin and AutoJoin.roundDone or nil,
    }
    local success, jsonStr = pcall(HttpService.JSONEncode, HttpService, data)
    if success then pcall(writefile, ConfigFile, jsonStr) end
end

local SavedConfig = LoadConfig()
if SavedConfig.loopEnabled ~= nil then State.loopEnabled = SavedConfig.loopEnabled end
if SavedConfig.autoSkipVote ~= nil then State.autoSkipVote = SavedConfig.autoSkipVote end
if SavedConfig.autoRejoinEnabled ~= nil then State.autoRejoinEnabled = SavedConfig.autoRejoinEnabled end
if SavedConfig.recordName then State.recordName = SavedConfig.recordName end
if SavedConfig.selectedMacroName then State.selectedMacroName = SavedConfig.selectedMacroName end
local hiddenGui = gethui and gethui() or game:GetService("CoreGui")
local existingMenu = hiddenGui:FindFirstChild("Rayfield")
if existingMenu then existingMenu:Destroy() end

-- Rayfield：缓存优先，失败重试多镜像
local RayfieldCache = MacroFolder .. "/rayfield_cache.lua"
local RayfieldUrls = {
    "https://fastly.jsdelivr.net/gh/SiriusSoftwareLtd/Rayfield@main/source.lua",  -- 实测可用
    "https://sirius.menu/rayfield",
    "https://cdn.jsdelivr.net/gh/SiriusSoftwareLtd/Rayfield@main/source.lua",
    "https://raw.githubusercontent.com/SiriusSoftwareLtd/Rayfield/main/source.lua",
}

local function LooksLikeRayfield(source)
    return type(source) == "string" and #source > 5000
        and string.find(source, "Rayfield", 1, true) ~= nil
end

local function LoadRayfieldSource()
    local okCache, cached = pcall(readfile, RayfieldCache)
    if okCache and LooksLikeRayfield(cached) then return cached, "本地缓存" end

    for _, url in ipairs(RayfieldUrls) do
        for attempt = 1, 3 do
            local ok, source = pcall(function() return game:HttpGet(url) end)
            if ok and LooksLikeRayfield(source) then
                pcall(writefile, RayfieldCache, source)
                return source, url
            end
            task.wait(2)
        end
    end
    return nil, nil
end

local rayfieldSource, rayfieldFrom = LoadRayfieldSource()
if not rayfieldSource then
    local message = "Rayfield 下载失败（HTTP 503/网络问题），3 个地址 × 3 次都失败了。"
        .. "过几分钟再执行；或手动把一个可用的 rayfield 源码存成 TWD_Macros/rayfield_cache.lua 就能离线加载。"
    PushLog(message)
    error(message)
end

local Rayfield = loadstring(rayfieldSource)()
local Window = Rayfield:CreateWindow({
    Name = "vvss88", LoadingTitle = "vvss88", LoadingSubtitle = "录制与回放",
    ConfigurationSaving = { Enabled = false }, KeySystem = false,
})

local PlayTab = Window:CreateTab("宏播放", nil)
local RecordTab = Window:CreateTab("录制", nil)
local LogTab = Window:CreateTab("日志", nil)

local statusLabel = PlayTab:CreateLabel("状态: 初始化中")
PlayTab:CreateSection("宏文件")

local macroDropdown
macroDropdown = PlayTab:CreateDropdown({
    Name = "选择宏", Options = { "暂无宏文件" }, CurrentOption = { State.selectedMacroName or "暂无宏文件" }, MultipleOptions = false,
    Callback = function(option)
        local selection = option
        if type(option) == "table" then selection = option[1] end
        State.selectedMacroName = selection
        PushLog("已选择宏: " .. tostring(selection))
        SaveConfig()
    end,
})

local function RefreshMacroList()
    local macroFiles = ListMacroFiles()
    if #macroFiles == 0 then macroFiles = { "暂无宏文件" } end
    macroDropdown:Refresh(macroFiles)

    if State.selectedMacroName and table.find(macroFiles, State.selectedMacroName) then
        macroDropdown:Set({ State.selectedMacroName })
    elseif #macroFiles > 0 then
        State.selectedMacroName = macroFiles[1]
        macroDropdown:Set({ macroFiles[1] })
    end
end

PlayTab:CreateButton({ Name = "刷新宏列表", Callback = function() RefreshMacroList(); PushLog("宏列表已刷新") end })
PlayTab:CreateSection("播放控制")

local function StartMacroPlayback()
    if State.manualStartInProgress then return end
    State.manualStartInProgress = true
    task.delay(1, function() State.manualStartInProgress = false end)
    State.autoStartedThisMatch = true

    if Recorder.recording then
        local savedPath = Recorder:Stop()
        if savedPath then
            PushLog("播放前已自动停止录制并保存: " .. savedPath)
            RefreshMacroList()
            local fileName = savedPath:match("([^\\/]+)$")
            if fileName then State.selectedMacroName = fileName; macroDropdown:Set({ fileName }); SaveConfig() end
        end
        task.wait(0.3)
    end

    if not State.selectedMacroName or State.selectedMacroName == "暂无宏文件" then PushLog("未选择宏文件"); return end
    local path = MacroFolder .. "/" .. State.selectedMacroName
    local readSuccess, source = pcall(function() return readfile(path) end)
    if not readSuccess or not source then PushLog("读取失败: " .. tostring(source)); return end
    if State.macroRunning then UnifiedMacroApi:StopAll(); task.wait(0.5) end
    State.running = true
    if not State:IsMatchOver() and State:GetWave() >= 1 and not State:IsReadyVoting() then PushLog("警告: 当前对局已开始，回放时间点可能已过期") end
        if State.selectedMacroName:sub(-5) == ".json" then
        local decodeSuccess, data = pcall(function() return HttpService:JSONDecode(source) end)
        if not decodeSuccess or not data then PushLog("解析 JSON 失败"); return end

        task.spawn(function()
            local api = getgenv().UnifiedMacroApi
            State.macroRunning = true
            if data.loadout and #data.loadout > 0 then PushLog("宏 loadout: " .. table.concat(data.loadout, ", ")) end
            if data.map then PushLog("宏地图: " .. tostring(data.map) .. " / " .. tostring(data.difficulty or "?")) end

            while State.running do
                api:Loadout(data.loadout or {})
                api:Map(data.map or "未知", data.difficulty or "未知")
                api:Start()

                local playbackMap = {}
                local failedTargets = {}

                for _, act in ipairs(data.actions or {}) do
                    if not State.running then break end
                    if act.action == "Place" then
                        local pos = Vector3.new(act.pos.x, act.pos.y, act.pos.z)
                        local uid = api:Place(act.towerName, pos, act.rot, act.time, act.wave)
                        if uid then
                            playbackMap[act.name] = uid
                            if act.level and act.level > 1 then
                                local t = SharedTowerData:FindFirstChild(uid)
                                if t and tonumber(t:GetAttribute("Level")) ~= act.level then
                                    PushLog(string.format("警告: %s 初始等级 %s != 录制 %s", act.name, tostring(t:GetAttribute("Level")), tostring(act.level)))
                                end
                            end
                        else
                            failedTargets[act.name] = true
                        end
                    elseif act.action == "Upgrade" then
                        local uid = playbackMap[act.target]
                        if uid then api:Upgrade(uid, act.time, act.wave) elseif failedTargets[act.target] then PushLog("跳过升级: 前置放置失败 " .. tostring(act.target)) end
                    elseif act.action == "Sell" then
                        local uid = playbackMap[act.target]
                        if uid then api:Sell(uid, act.time, act.wave) elseif failedTargets[act.target] then PushLog("跳过出售: 前置放置失败 " .. tostring(act.target)) end
                    elseif act.action == "SetTarget" then
                        local uid = playbackMap[act.target]
                        if uid then api:SetTarget(uid, act.targetMode, act.time, act.wave) elseif failedTargets[act.target] then PushLog("跳过切换优先级: 前置放置失败 " .. tostring(act.target)) end
                    elseif act.action == "Skill" then
                        local uid = playbackMap[act.target]
                        if uid then api:Skill(uid, act.ability, act.time, act.wave) elseif failedTargets[act.target] then PushLog("跳过技能: 前置放置失败 " .. tostring(act.target)) end
                    elseif act.action == "WaitWave" then api:WaitWave(act.wave, 0, act.wave)
                    elseif act.action == "Ready" then api:Ready(act.time, act.wave)
                    elseif act.action == "Speed" then api:Speed(act.speedValue, act.time, act.wave)
                    elseif act.action == "Vote" then api:Vote(act.difficultyName, act.time, act.wave) end
                end

                if not State.loopEnabled then break end
                api:WaitForMatchEnd()
                if not State.running then break end
                task.wait(2)
                if not api:WaitForNextMatch() then break end
                task.wait(1)
            end
            State.macroRunning = false
        end)
        PushLog("开始播放 (JSON): " .. State.selectedMacroName)
    else
        local chunk, compileError = loadstring(source)
        if not chunk then PushLog("编译失败: " .. tostring(compileError)); return end
        task.spawn(function() local success, runtimeError = pcall(chunk); if not success then PushLog("运行出错: " .. tostring(runtimeError)) end end)
        PushLog("开始播放 (TXT): " .. State.selectedMacroName)
    end
end

PlayTab:CreateButton({ Name = "播放选中的宏", Callback = StartMacroPlayback })
PlayTab:CreateButton({ Name = "停止播放", Callback = function() State.running = false; State.macroRunning = false; PushLog("已请求停止播放") end })

PlayTab:CreateToggle({ Name = "循环执行", CurrentValue = State.loopEnabled, Flag = "LoopEnabled", Callback = function(value) State.loopEnabled = value; PushLog("循环执行: " .. (value and "开" or "关")); SaveConfig() end })
PlayTab:CreateToggle({ Name = "自动同意跳波投票", CurrentValue = State.autoSkipVote, Flag = "AutoSkipVote", Callback = function(value) State.autoSkipVote = value; PushLog("自动同意跳波: " .. (value and "开" or "关")); SaveConfig() end })

-- 自动进图
AutoJoin = {
    map = "Invaded City",
    friendsOnly = true,
    autoRun = true,
    autoReturn = true,
    targetPos = Vector3.new(2153.97, 65.39, 1394.76),
    mapOptions = { "Invaded City", "Outskirts", "Wasteland" },
    running = false,
    tries = 0,
    roundMode = "1 把",
    roundTarget = 1,
    roundDone = 0,
    roundTargetLoaded = false,
    rejoinBroken = false,
    soloGuard = true,     -- 选图点有别人就等，避免被合并进别人的局
    padRadius = 35,       -- 多远算“有人在选图点”（实测对方站 29 格）
    soloMaxWait = 600,    -- 最多等多久（秒），超时照样进
    blocked = false,      -- 局内检测到别人 → true，宏不回放
}

local AutoJoinFile = MacroFolder .. "/twd_autojoin.json"

local function LoadAutoJoinConfig()
    -- 回合设置：存 twd_config.json
    if type(SavedConfig.roundMode) == "string" and SavedConfig.roundMode ~= "" then
        AutoJoin.roundMode = SavedConfig.roundMode
    end
    if type(SavedConfig.roundTarget) == "number" and SavedConfig.roundTarget ~= 0 then
        AutoJoin.roundTarget = (SavedConfig.roundTarget < 0) and math.huge or SavedConfig.roundTarget
        AutoJoin.roundTargetLoaded = true
    end
    if type(SavedConfig.roundDone) == "number" and SavedConfig.roundDone >= 0 then
        AutoJoin.roundDone = math.floor(SavedConfig.roundDone)
    end

    -- ② 进图设置：存在 twd_autojoin.json
    local ok, content = pcall(readfile, AutoJoinFile)
    if not ok or not content then return end
    local decodeOk, data = pcall(function() return HttpService:JSONDecode(content) end)
    if not decodeOk or type(data) ~= "table" then return end
    if type(data.map) == "string" and data.map ~= "" then AutoJoin.map = data.map end
    if type(data.friendsOnly) == "boolean" then AutoJoin.friendsOnly = data.friendsOnly end
    if type(data.autoRun) == "boolean" then AutoJoin.autoRun = data.autoRun end
    if type(data.autoReturn) == "boolean" then AutoJoin.autoReturn = data.autoReturn end
    if type(data.soloGuard) == "boolean" then AutoJoin.soloGuard = data.soloGuard end
end

local function SaveAutoJoinConfig()
    local data = {
        map = AutoJoin.map,
        friendsOnly = AutoJoin.friendsOnly,
        autoRun = AutoJoin.autoRun,
        autoReturn = AutoJoin.autoReturn,
        soloGuard = AutoJoin.soloGuard,
    }
    local ok, json = pcall(function() return HttpService:JSONEncode(data) end)
    if ok then pcall(writefile, AutoJoinFile, json) end
end

LoadAutoJoinConfig()

local function AutoJoinEvent()
    return RemoteEvents and RemoteEvents:FindFirstChild("MatchmakingEvent")
end

local function AutoJoinInMatch()
    if workspace:FindFirstChild("GameConfig") then return true end
    local startedAt = workspace:GetAttribute("MatchStartedAt")
    if typeof(startedAt) == "number" then
        local ok, now = pcall(function() return workspace:GetServerTimeNow() end)
        if ok and now - startedAt < 90 then return true end
    end
    return false
end

local function AutoJoinJustEnded()
    local endedAt = workspace:GetAttribute("MatchEndedAt")
    if typeof(endedAt) ~= "number" then return false end
    local ok, now = pcall(function() return workspace:GetServerTimeNow() end)
    return ok and (now - endedAt) < 3
end

local function AutoJoinWaitFor(seconds, fn)
    local t0 = os.clock()
    while os.clock() - t0 < seconds do
        local ok, res = pcall(fn)
        if ok and res then return true, os.clock() - t0 end
        task.wait(0.2)
    end
    return false, seconds
end

local function AutoJoinHRP()
    local char = LocalPlayer.Character
    return char and char:FindFirstChild("HumanoidRootPart")
end

local function AutoJoinDistance()
    local hrp = AutoJoinHRP()
    if not hrp then return math.huge end
    return (hrp.Position - AutoJoin.targetPos).Magnitude
end

-- 局内单人检查
local function AutoJoinCheckSolo(seconds)
    for _ = 1, seconds do
        task.wait(1)
        local root = AutoJoinHRP()
        if root then
            for _, player in ipairs(Players:GetPlayers()) do
                if player ~= LocalPlayer then
                    local other = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
                    if other and (other.Position - root.Position).Magnitude <= 400 then
                        return player.Name
                    end
                end
            end
        end
    end
    return nil
end

local function AutoJoinTeleport()
    if not AutoJoinWaitFor(20, function() return AutoJoinHRP() ~= nil end) then
        PushLog("自动进图: 角色没加载出来")
        return false
    end
    for attempt = 1, 3 do
        local hrp = AutoJoinHRP()
        if not hrp then return false end
        local ok = pcall(function()
            hrp.CFrame = CFrame.new(AutoJoin.targetPos + Vector3.new(0, 3, 0))
            if hrp.AssemblyLinearVelocity then hrp.AssemblyLinearVelocity = Vector3.zero end
        end)
        if ok and AutoJoinWaitFor(4, function() return AutoJoinDistance() <= 12 end) then
            return true
        end
        task.wait(0.5)
    end
    PushLog("自动进图: 传送没到位，继续发包")
    return false
end

local function AutoJoinGap(label)
    local seconds = math.random(40, 50) / 10
    PushLog(string.format("自动进图: %s，等 %.1f 秒", label, seconds))
    task.wait(seconds)
end

local function AutoJoinChangeData(name, value)
    local ev = AutoJoinEvent()
    if not ev then return false end
    return pcall(function()
        ev:FireServer("ChangeData", { Name = name, NewValue = value })
    end)
end

local function AutoJoinSelect()
    local ev = AutoJoinEvent()
    if not ev then return false end
    return pcall(function() ev:FireServer("SelectButton") end)
end

-- 最近玩家距离
local function AutoJoinNearestOther()
    local bestDistance, bestName = math.huge, nil
    for _, player in ipairs(Players:GetPlayers()) do
        if player ~= LocalPlayer then
            local character = player.Character
            local root = character and character:FindFirstChild("HumanoidRootPart")
            if root then
                local distance = (root.Position - AutoJoin.targetPos).Magnitude
                if distance < bestDistance then
                    bestDistance, bestName = distance, player.Name
                end
            end
        end
    end
    return bestDistance, bestName
end

local function AutoJoinSomeoneNearPad()
    if not AutoJoin.soloGuard then return false, nil, math.huge end
    local distance, name = AutoJoinNearestOther()
    return distance <= AutoJoin.padRadius, name, distance
end

local function AutoJoinWaitPadClear()
    if not AutoJoin.soloGuard then return true end
    local nearDistance, nearName = AutoJoinNearestOther()
    if nearName and nearDistance < 150 then
        PushLog(string.format("自动进图: 最近玩家 %s 距选图点 %.0f 格（判定半径 %d）",
            nearName, nearDistance, AutoJoin.padRadius))
    end

    local waited = 0
    local warned = false
    while true do
        local busy, who, distance = AutoJoinSomeoneNearPad()
        if not busy then
            if warned then PushLog("自动进图: 选图点清空了，开始进图") end
            return true
        end
        if not warned then
            PushLog(string.format("自动进图: %s 离选图点 %.0f 格，等 ta 走（单人保护）", tostring(who), distance))
            warned = true
        end
        if waited >= AutoJoin.soloMaxWait then
            PushLog("自动进图: 等了 " .. waited .. " 秒还没人走")
            return false
        end
        task.wait(3)
        waited = waited + 3
    end
end

-- 落地后再等
local function AutoJoinWaitAfterTeleport()
    if not AutoJoin.soloGuard then return true end
    local busy, who, distance = AutoJoinSomeoneNearPad()
    if not busy then return true end
    PushLog(string.format("自动进图: 落地后 %s 距我 %.0f 格也在点上，等人走", tostring(who), distance))
    local waited = 0
    while waited < 60 do
        task.wait(3)
        waited = waited + 3
        if not AutoJoinSomeoneNearPad() then
            PushLog("自动进图: 人走了，继续")
            return true
        end
    end
    return false
end

local autoJoinStatusLabel

local function RunAutoJoinOnce()
    if AutoJoin.running then return end
    if not AutoJoinEvent() then PushLog("自动进图: 没有 MatchmakingEvent"); return end
    if AutoJoinInMatch() then PushLog("自动进图: 已经在对局里，跳过"); return end

    AutoJoin.running = true
    if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 运行中") end

    task.spawn(function()
        local ok, err = pcall(function()
            -- ① 清场
            if not AutoJoinWaitPadClear() then
                PushLog("自动进图: 点上一直有人，本把不进")
                AutoJoin.tries = 0
                return
            end
            if AutoJoinInMatch() then PushLog("自动进图: 还没发包就进图了"); return end

            -- ② 传送
            AutoJoinTeleport()
            task.wait(1)
            if AutoJoinInMatch() then PushLog("自动进图: 还没发包就进图了"); return end

            -- ③ 落地后：点上有人就等，最多 60 秒
            if not AutoJoinWaitAfterTeleport() then
                PushLog("自动进图: 60 秒内一直有人，本把放弃")
                AutoJoin.tries = 0
                return
            end

            AutoJoinChangeData("FriendsOnly", AutoJoin.friendsOnly)

            AutoJoinGap("仅好友后")
            if AutoJoinInMatch() then PushLog("自动进图: 这期间进图了"); return end

            AutoJoinChangeData("Map", AutoJoin.map)

            AutoJoinGap("选图后")
            if AutoJoinInMatch() then PushLog("自动进图: 这期间进图了"); return end

            -- ④ 发包前再查
            if AutoJoin.soloGuard then
                local busy, who, distance = AutoJoinSomeoneNearPad()
                if busy then
                    PushLog(string.format("自动进图: %s 又站在点上了（%.0f 格），本把不发进图包",
                        tostring(who), distance))
                    AutoJoin.tries = 0
                    return
                end
            end

            AutoJoinSelect()
            AutoJoinGap("第 1 个 SelectButton 后")
            AutoJoinSelect()
            PushLog("自动进图: 已发 " .. AutoJoin.map)

            local joined, secs = AutoJoinWaitFor(12, AutoJoinInMatch)
            if joined then
                PushLog(string.format("自动进图: 进图成功（%.1f 秒），确认单人…", secs))
                AutoJoin.blocked = true            -- 先按“非单人”处理，等检查结果
                local intruder = AutoJoinCheckSolo(5)
                if intruder then
                    PushLog("自动进图: 局内有 " .. intruder .. "，宏不回放")
                    if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 局内有别人（不回放）") end
                else
                    AutoJoin.blocked = false
                    PushLog("自动进图: 单人确认")
                    if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 单人对局") end
                end
            else
                PushLog("自动进图: 12 秒内没进图（检查传送点 / 地图名）")
                if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 没进去") end
            end
        end)
        if not ok then PushLog("自动进图出错: " .. tostring(err)) end
        AutoJoin.running = false
    end)
end

PlayTab:CreateSection("大厅自动进图")
autoJoinStatusLabel = PlayTab:CreateLabel("自动进图: 待命（地图 " .. AutoJoin.map .. "）")

PlayTab:CreateDropdown({
    Name = "进图地图",
    Options = AutoJoin.mapOptions,
    CurrentOption = { AutoJoin.map },
    MultipleOptions = false,
    Callback = function(option)
        local sel = option
        if type(option) == "table" then sel = option[1] end
        if type(sel) == "string" and sel ~= "" then
            AutoJoin.map = sel
            SaveAutoJoinConfig()
            PushLog("自动进图地图: " .. sel)
            if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 待命（地图 " .. sel .. "）") end
        end
    end,
})

PlayTab:CreateInput({
    Name = "自定义地图名",
    CurrentValue = "",
    PlaceholderText = "不填就用上面的下拉",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        if type(text) == "string" and text ~= "" then
            AutoJoin.map = text
            SaveAutoJoinConfig()
            PushLog("自动进图地图改为: " .. text)
        end
    end,
})

PlayTab:CreateToggle({
    Name = "单人保护 (选图点有人就等)",
    CurrentValue = AutoJoin.soloGuard,
    Callback = function(value)
        AutoJoin.soloGuard = value
        SaveAutoJoinConfig()
        PushLog("单人保护: " .. (value and "开" or "关"))
    end,
})

PlayTab:CreateToggle({
    Name = "仅好友加入 (FriendsOnly)",
    CurrentValue = AutoJoin.friendsOnly,
    Callback = function(value)
        AutoJoin.friendsOnly = value
        SaveAutoJoinConfig()
        PushLog("仅好友加入: " .. (value and "开" or "关"))
    end,
})

PlayTab:CreateToggle({
    Name = "自动进图 (大厅自动跑)",
    CurrentValue = AutoJoin.autoRun,
    Callback = function(value)
        AutoJoin.autoRun = value
        SaveAutoJoinConfig()
        PushLog("自动进图: " .. (value and "开" or "关"))
    end,
})

PlayTab:CreateToggle({
    Name = "每局结束自动回大厅",
    CurrentValue = AutoJoin.autoReturn,
    Callback = function(value)
        AutoJoin.autoReturn = value
        SaveAutoJoinConfig()
        PushLog("局末自动回大厅: " .. (value and "开" or "关"))
    end,
})

PlayTab:CreateButton({ Name = "立即进图一次 (测试)", Callback = function() RunAutoJoinOnce() end })

task.spawn(function()
    local lobbySince = nil
    local lastTry = 0
    while getgenv().UnifiedMacroState == State do
        task.wait(1)
        if not AutoJoin.autoRun then
            lobbySince, AutoJoin.tries = nil, 0
        elseif AutoJoinInMatch() or AutoJoinJustEnded() then
            lobbySince, AutoJoin.tries = nil, 0
        elseif not AutoJoin.running then
            lobbySince = lobbySince or os.time()
            local waited = os.time() - lobbySince
            local cooldownOk = (lastTry == 0) or (os.time() - lastTry >= 30)
            if waited >= 3 and AutoJoin.tries < 2 and cooldownOk then
                AutoJoin.tries = AutoJoin.tries + 1
                lastTry = os.time()
                RunAutoJoinOnce()
            end
        end
    end
end)

-- 局内持续检查
task.spawn(function()
    while getgenv().UnifiedMacroState == State do
        task.wait(3)
        if not AutoJoinInMatch() then
            AutoJoin.blocked = false
        else
            local root = AutoJoinHRP()
            if root then
                local intruder = nil
                for _, player in ipairs(Players:GetPlayers()) do
                    if player ~= LocalPlayer then
                        local other = player.Character and player.Character:FindFirstChild("HumanoidRootPart")
                        if other and (other.Position - root.Position).Magnitude <= 400 then
                            intruder = player.Name
                            break
                        end
                    end
                end

                if intruder then
                    if not AutoJoin.blocked then
                        AutoJoin.blocked = true
                        PushLog("自动进图: 局内出现 " .. intruder .. "，停止回放")
                        if State.macroRunning then
                            State.running = false
                            State.macroRunning = false
                        end
                        if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 局内有别人（不回放）") end
                    end
                elseif AutoJoin.blocked then
                    AutoJoin.blocked = false
                    PushLog("自动进图: 局内只剩自己，恢复回放")
                    if autoJoinStatusLabel then autoJoinStatusLabel:Set("自动进图: 单人对局") end
                end
            end
        end
    end
end)

-- 局末回大厅：点 LobbyButton，失败兜底 Rejoin
-- 结算后延迟点返回
local ReturnDelay = 0

local function ReturnTextLooksLikeBackToLobby(text)
    if type(text) ~= "string" or text == "" then return false end
    local lower = string.lower(text)
    return string.find(lower, "back to lobby", 1, true) ~= nil
        or string.find(lower, "返回大厅", 1, true) ~= nil
end

-- 逐层查可见性
local function ReturnDeepVisible(obj)
    local node = obj
    while node and node ~= game do
        if node:IsA("LayerCollector") and not node.Enabled then return false end
        if node:IsA("GuiObject") and not node.Visible then return false end
        node = node.Parent
    end
    return true
end

local function ReturnIsLobbyButton(obj)
    if not obj or not obj:IsA("GuiButton") then return false end
    if string.find(string.lower(obj.Name), "lobbybutton", 1, true) then return true end
    if obj:IsA("TextButton") and ReturnTextLooksLikeBackToLobby(obj.Text) then return true end
    return false
end

-- 找结算界面
local function ReturnFindResultsGui()
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui")
    if not playerGui then return nil end
    for _, name in ipairs({ "Defeat", "Victory", "Results" }) do
        local gui = playerGui:FindFirstChild(name)
        if gui and gui:IsA("ScreenGui") and gui.Enabled then return gui end
    end
    for _, gui in ipairs(playerGui:GetChildren()) do
        if gui:IsA("ScreenGui") and gui.Enabled then
            local button = gui:FindFirstChild("LobbyButton", true)
            if button and ReturnIsLobbyButton(button) then return gui end
        end
    end
    return nil
end

local function ReturnFindBackToLobbyButton(screen)
    local gui = screen or ReturnFindResultsGui()
    if not gui then return nil end
    local button = gui:FindFirstChild("LobbyButton", true)
    if button and ReturnIsLobbyButton(button) and ReturnDeepVisible(button) then return button end
    return nil
end

local function ReturnFireButton(button)
    if getconnections then
        for _, eventName in ipairs({ "Activated", "MouseButton1Click" }) do
            local signal = button[eventName]
            if signal then
                local ok, connections = pcall(getconnections, signal)
                if ok and connections and #connections > 0 then
                    for _, connection in ipairs(connections) do
                        pcall(function() connection.Function() end)
                    end
                    return true
                end
            end
        end
    end
    if firesignal then
        local ok1 = pcall(firesignal, button.Activated)
        if ok1 then return true end
        local ok2 = pcall(firesignal, button.MouseButton1Click)
        if ok2 then return true end
    end
    return false
end

-- 每 5 秒点一次，界面消失即停
local ReturnInterval = 5

local function ReturnToLobby()
    for _ = 1, 24 do
        local screen = ReturnFindResultsGui()
        if not screen then return true end
        local button = ReturnFindBackToLobbyButton(screen)
        if button then ReturnFireButton(button) end
        task.wait(ReturnInterval)
    end

    pcall(function() RemoteEvents.ResultsAction:FireServer("Shown") end)
    task.wait(0.2)
    pcall(function() RemoteEvents.ResultsAction:FireServer("Rejoin") end)
    PushLog("自动回大厅: 2 分钟没成功，发了兜底 Rejoin")
    return false
end

-- 打 N 把再回大厅
local RoundModes = { "1 把", "2 把", "3 把", "5 把", "10 把", "随机 1-3 把", "随机 1-5 把", "一直连打（不回大厅）" }

local function ResolveRoundTarget(mode)
    if mode == "2 把" then return 2 end
    if mode == "3 把" then return 3 end
    if mode == "5 把" then return 5 end
    if mode == "10 把" then return 10 end
    if mode == "随机 1-3 把" then return math.random(1, 3) end
    if mode == "随机 1-5 把" then return math.random(1, 5) end
    if mode == "一直连打（不回大厅）" then return math.huge end
    return 1
end

if not AutoJoin.roundTargetLoaded then
    AutoJoin.roundTarget = ResolveRoundTarget(AutoJoin.roundMode)
    AutoJoin.roundDone = 0          -- 没有目标却有进度的情况，重开一组
elseif AutoJoin.roundDone > AutoJoin.roundTarget then
    AutoJoin.roundDone = 0          -- 存档比目标还大（改过设置），重开
end
AutoJoin.roundTargetLoaded = true
SaveConfig()                        -- 随机目标写进 twd_config.json，重载后不重抽

local roundLabel

local function UpdateRoundLabel()
    if not roundLabel then return end
    local target = AutoJoin.roundTarget
    local targetText = (target == math.huge) and "∞" or tostring(target)
    roundLabel:Set(string.format("本组进度: 已打 %d 把 / 目标 %s 把（%s）", AutoJoin.roundDone, targetText, AutoJoin.roundMode))
end

local function ResetRoundGroup()
    AutoJoin.roundDone = 0
    AutoJoin.roundTarget = ResolveRoundTarget(AutoJoin.roundMode)
    AutoJoin.roundTargetLoaded = true
    UpdateRoundLabel()
    SaveConfig()
end

local function StartNextRound()
    if AutoJoin.rejoinBroken then
        PushLog("本组继续: Rejoin 之前没生效，直接回大厅重进（计数保留）")
        ReturnToLobby("Rejoin 已失效")
        return
    end
    pcall(function() RemoteEvents.ResultsAction:FireServer("Shown") end)
    task.wait(0.2)
    local ok = pcall(function() RemoteEvents.ResultsAction:FireServer("Rejoin") end)
    PushLog("本组继续: 已发 Rejoin 续下一把 " .. (ok and "" or "(发送失败)"))
    task.wait(6)
    if ReturnFindBackToLobbyButton() or ReturnFindResultsGui() then
        AutoJoin.rejoinBroken = true
        PushLog("本组继续: Rejoin 没生效，标记失效，改回大厅重进（计数保留）")
        ReturnToLobby()
    end
end

PlayTab:CreateDropdown({
    Name = "打几把后回大厅",
    Options = RoundModes,
    CurrentOption = { AutoJoin.roundMode },
    MultipleOptions = false,
    Callback = function(option)
        local sel = option
        if type(option) == "table" then sel = option[1] end
        if type(sel) == "string" and sel ~= "" then
            AutoJoin.roundMode = sel
            ResetRoundGroup()
            PushLog("回合设置: " .. sel)
        end
    end,
})

roundLabel = PlayTab:CreateLabel("本组进度: 0 把")
UpdateRoundLabel()

PlayTab:CreateButton({ Name = "重置本组计数", Callback = function() ResetRoundGroup(); PushLog("已重置本组计数") end })

PlayTab:CreateButton({ Name = "立即回大厅一次 (测试)", Callback = function() task.spawn(function() ReturnToLobby() end) end })

task.spawn(function()
    local wasInMatch = false
    local handled = false
    local lastHandled = 0
    while getgenv().UnifiedMacroState == State do
        task.wait(1)
        if not AutoJoin.autoReturn then
            wasInMatch, handled = false, false
        else
            if AutoJoinInMatch() then wasInMatch = true end
            local screen = ReturnFindResultsGui()

            if screen then
                -- 进过对局 + 结算界面出现
                if wasInMatch and not handled and (os.clock() - lastHandled) > 20 then
                    handled = true
                    lastHandled = os.clock()
                    wasInMatch = false
                    AutoJoin.roundDone = AutoJoin.roundDone + 1
                    SaveConfig()
                    UpdateRoundLabel()
                    if AutoJoin.roundDone < AutoJoin.roundTarget then
                        StartNextRound()
                    else
                        ReturnToLobby()
                        ResetRoundGroup()
                    end
                end
            else
                handled = false
            end
        end
    end
end)

do
    local VoteConfig = { enabled = false, targetDifficulty = "Nightmare", validModes = { "Easy", "Medium", "Hard", "Nightmare" } }
    local VoteConfigFile = MacroFolder .. "/twd_autovote_config.json"

    local function isValidMode(mode) for _, m in ipairs(VoteConfig.validModes) do if m == mode then return true end end return false end
    local function LoadVoteConfig()
        local ok, content = pcall(readfile, VoteConfigFile)
        if not ok or not content then return end
        local decodeOk, data = pcall(function() return HttpService:JSONDecode(content) end)
        if not decodeOk or type(data) ~= "table" then return end
        if type(data.enabled) == "boolean" then VoteConfig.enabled = data.enabled end
        if type(data.targetDifficulty) == "string" and isValidMode(data.targetDifficulty) then VoteConfig.targetDifficulty = data.targetDifficulty end
    end

    local function SaveVoteConfig()
        local data = { enabled = VoteConfig.enabled, targetDifficulty = VoteConfig.targetDifficulty }
        local ok, json = pcall(function() return HttpService:JSONEncode(data) end)
        if ok then pcall(writefile, VoteConfigFile, json) end
    end
    LoadVoteConfig()

    local VoteRemote = RemoteEvents:WaitForChild("CastDifficultyVote")
    local ReadyRemote = RemoteEvents:WaitForChild("ReadyUp")
    local function voteOnce() if not isValidMode(VoteConfig.targetDifficulty) then return end; pcall(function() VoteRemote:FireServer(VoteConfig.targetDifficulty) end) end
    local function readyUp() pcall(function() ReadyRemote:FireServer() end) end
    local isRunning = false

    local function RunAutoVoteOnce()
        if isRunning then return end
        isRunning = true
        task.spawn(function()
            if not VoteConfig.enabled then isRunning = false; return end
            task.wait(5); if not VoteConfig.enabled then isRunning = false; return end
            voteOnce(); task.wait(1); if not VoteConfig.enabled then isRunning = false; return end
            voteOnce(); task.wait(15); if not VoteConfig.enabled then isRunning = false; return end
            readyUp(); isRunning = false
        end)
    end

    PlayTab:CreateSection("自动投票")
    PlayTab:CreateDropdown({ Name = "目标难度", Options = VoteConfig.validModes, CurrentOption = { VoteConfig.targetDifficulty }, MultipleOptions = false, Callback = function(option) local sel = option; if type(option) == "table" then sel = option[1] end; VoteConfig.targetDifficulty = sel; SaveVoteConfig() end })
    PlayTab:CreateToggle({ Name = "自动投票 (单次)", CurrentValue = VoteConfig.enabled, Callback = function(value) VoteConfig.enabled = value; SaveVoteConfig(); if value then RunAutoVoteOnce() end end })
    if VoteConfig.enabled then RunAutoVoteOnce() end
end
RecordTab:CreateSection("录制设置")
local recordNameLabel = RecordTab:CreateLabel("当前宏名称: " .. State.recordName)
local recordStatusLabel = RecordTab:CreateLabel("录制状态: 未开始")
RecordTab:CreateInput({ Name = "宏名称", CurrentValue = State.recordName, PlaceholderText = "输入宏名称后回车", RemoveTextAfterFocusLost = false, Callback = function(text) if text and text ~= "" then State.recordName = text; recordNameLabel:Set("当前宏名称: " .. text); SaveConfig() end end })
RecordTab:CreateButton({ Name = "开始录制", Callback = function() if Recorder:Start(State.recordName or "未命名") then recordStatusLabel:Set("录制状态: 录制中 (" .. Recorder.macroName .. ")") else recordStatusLabel:Set("录制状态: 启动失败") end end })
RecordTab:CreateButton({ Name = "停止录制并保存", Callback = function() local savedPath = Recorder:Stop(); if savedPath then recordStatusLabel:Set("录制状态: 已保存 " .. savedPath); RefreshMacroList(); local fileName = savedPath:match("([^\\/]+)$"); if fileName then State.selectedMacroName = fileName; macroDropdown:Set({ fileName }); SaveConfig() end else recordStatusLabel:Set("录制状态: 保存失败或未在录制") end end })

LogTab:CreateSection("日志")
LogParagraph = LogTab:CreateParagraph({ Title = "最近日志", Content = #logHistory > 0 and table.concat(logHistory, "\n") or "暂无日志" })
RefreshMacroList()

local skipVoteHandled = false
local function AutoAgreeSkipVote()
    if not State.autoSkipVote then return end
    local playerGui = LocalPlayer:FindFirstChild("PlayerGui"); if not playerGui then return end
    local coreGui = playerGui:FindFirstChild("CoreGui"); if not coreGui then return end
    local skipFrame = coreGui:FindFirstChild("SkipWaveFrame"); if not skipFrame or not skipFrame.Visible then skipVoteHandled = false; return end
    if skipVoteHandled then return end
    local agreeButton = skipFrame:FindFirstChild("Agree"); if not agreeButton or not agreeButton.Visible then return end
    skipVoteHandled = true
    if getconnections then
        local connections = getconnections(agreeButton.Activated)
        if connections and #connections > 0 then
            for _, connection in ipairs(connections) do pcall(function() connection.Function() end) end
            return
        end
    end
    if firesignal then pcall(firesignal, agreeButton.Activated) end
end

local RejoinConfig = { delayBeforeRejoin = 5, cooldown = 15, maxRetries = 3, retryDelay = 8, pollInterval = 0.5 }
local lastTriggerTime = 0
local isRejoining = false
local scriptStartTime = tick()

local function doRejoin()
    if isRejoining then return end
    if os.time() - lastTriggerTime < RejoinConfig.cooldown then return end
    isRejoining = true; lastTriggerTime = os.time()
    task.wait(RejoinConfig.delayBeforeRejoin)
    for attempt = 1, RejoinConfig.maxRetries do
        pcall(function() RemoteEvents.ResultsAction:FireServer("Shown") end)
        task.wait(0.2)
        pcall(function() RemoteEvents.ResultsAction:FireServer("Rejoin") end)
        task.wait(RejoinConfig.retryDelay)
    end
    isRejoining = false
end

task.spawn(function()
    local PlayerGui = LocalPlayer:WaitForChild("PlayerGui")
    local LoadingGui = PlayerGui:WaitForChild("Loading", 10)
    if not LoadingGui then return end
    while true do
        task.wait(RejoinConfig.pollInterval)
        if tick() - scriptStartTime < 30 then continue end
        if State.autoRejoinEnabled and not isRejoining and not AutoJoin.autoReturn then
            local endSeq = LoadingGui:FindFirstChild("EndSequence")
            local endSeqContent = LoadingGui:FindFirstChild("EndSequenceContent")
            if (endSeq and endSeq.Visible) or (endSeqContent and endSeqContent.Visible) then doRejoin() end
        end
    end
end)

local monitorAccumulator = 0
getgenv().UnifiedMacroHeartbeat = RunService.Heartbeat:Connect(function(deltaTime)
    monitorAccumulator = monitorAccumulator + deltaTime
    if monitorAccumulator < SCAN_INTERVAL then return end
    monitorAccumulator = 0
    pcall(AttachLobbyObjects)   -- 大厅里缺的对象，进对局后补挂上
    pcall(function()
        if State:RefreshMatchOrigin() then
            if Recorder.recording then
                local savedPath = Recorder:Stop()
                if savedPath then
                    recordStatusLabel:Set("录制状态: 已自动保存 " .. savedPath)
                    RefreshMacroList()
                    local fileName = savedPath:match("([^\\/]+)$")
                    if fileName then State.selectedMacroName = fileName; macroDropdown:Set({ fileName }); SaveConfig() end
                else
                    recordStatusLabel:Set("录制状态: 自动保存失败")
                end
                PushLog("检测到新局，已自动停止录制并保存，请重新开始录制")
            end
            TowerTracker:Reset(); State:ClearTowers()
        end
        TowerTracker:ScanEnvironment(); TowerTracker:ScanTowers(); AutoAgreeSkipVote()

        if State:GetWave() >= 1 and not State.macroRunning and not AutoJoin.blocked and not State.autoStartedThisMatch and not State.manualStartInProgress and State.loopEnabled and State.selectedMacroName and State.selectedMacroName ~= "暂无宏文件" then
            State.autoStartedThisMatch = true
            task.spawn(function() task.wait(1); if State:GetWave() >= 1 and not State.macroRunning then StartMacroPlayback() end end)
        end

        local phaseText = "大厅"
        if State:IsMatchOver() then phaseText = "结算中"
        elseif State:GetWave() >= 1 then phaseText = "战斗中"
        elseif State:IsReadyVoting() then phaseText = "准备阶段" end
        local totalWaveCount = tonumber(workspace:GetAttribute("WaveCount")) or 0

        statusLabel:Set(string.format("状态: %s | 波次: %d/%d | 计时: %ds | 塔: %d | 录制: %s | 播放: %s", phaseText, State:GetWave(), totalWaveCount, math.floor(State:GetClock()), #State.placedTowerIds, Recorder.recording and "开" or "关", State.macroRunning and "运行中" or "空闲"))
    end)
end)

PushLog("脚本已加载，共检测到 " .. #ListMacroFiles() .. " 个宏文件（录制时临时挂钩 RequestTowerAbility 以捕获技能）")


-- 附加功能：反反宏 / 自动拾取
local AuxTab = Window:CreateTab("辅助功能", nil)

local Aux = { antiAntiMacro = true, autoPickup = false, autoAbility = false, abilityInterval = 2 }  -- 默认开启：执行即生效，不用再手动点开关
getgenv().TwdAuxState = Aux

local AuxConfigFile = MacroFolder .. "/twd_aux_config.json"

local function LoadAuxConfig()
    local ok, content = pcall(readfile, AuxConfigFile)
    if not ok or not content then return end
    local decodeOk, data = pcall(function() return HttpService:JSONDecode(content) end)
    if not decodeOk or type(data) ~= "table" then return end
    if type(data.antiAntiMacro) == "boolean" then Aux.antiAntiMacro = data.antiAntiMacro end
    if type(data.autoPickup) == "boolean" then Aux.autoPickup = data.autoPickup end
    if type(data.autoAbility) == "boolean" then Aux.autoAbility = data.autoAbility end
    if tonumber(data.abilityInterval) then Aux.abilityInterval = math.clamp(tonumber(data.abilityInterval), 1, 15) end
end

local function SaveAuxConfig()
    local data = { antiAntiMacro = Aux.antiAntiMacro, autoPickup = Aux.autoPickup, autoAbility = Aux.autoAbility, abilityInterval = Aux.abilityInterval }
    local ok, json = pcall(function() return HttpService:JSONEncode(data) end)
    if ok then pcall(writefile, AuxConfigFile, json) end
end

LoadAuxConfig()

-- ==========================================
-- 反反宏 v2：直连 AntiMacro 远端
-- 协议（从客户端脚本反编译确认）：
--   客户端 FireServer("Open")
--   服务器回 OnClientEvent("Check", {Id, Options, Target, Style/Tone/Shade, Seconds, Tries})
--   客户端 FireServer("Answer", Id, 选项下标)
--   服务器回 "Passed" / "Wrong" / "Paused" / "Locked"
-- 所以根本不用去点界面上的按钮，直接把 Answer 发对就行。
-- ==========================================
AuxTab:CreateSection("反反宏")

local antiStatusLabel = AuxTab:CreateLabel("反反宏: " .. (Aux.antiAntiMacro and "开启" or "关闭"))

AuxTab:CreateToggle({
	Name = "启用反反宏",
	CurrentValue = Aux.antiAntiMacro,
	Callback = function(value)
		Aux.antiAntiMacro = value
		antiStatusLabel:Set("反反宏: " .. (value and "开启" or "关闭"))
		PushLog("反反宏: " .. (value and "开启" or "关闭"))
		SaveAuxConfig()
	end,
})

local AntiMacroRemote
do
	local ok, remote = pcall(function()
		return RemoteEvents:WaitForChild("AntiMacro", 10)
	end)
	if ok then AntiMacroRemote = remote end
	if not AntiMacroRemote then
		PushLog("[反反宏] 没找到 AntiMacro 远端，本功能停用")
	end
end

local AM = {
	id = nil,     -- 当前题号
	cands = {},   -- 可能正确的下拉下标，按可信度排序
	idx = 1,      -- 下一个要试的候选
	tries = 3,    -- 本题允许答几次
	sentAt = 0,   -- 上次发包时间
	waiting = false, -- 已发出答案，等服务端判定
}

-- 作答延迟（秒）：在 [MIN, MAX] 里随机；题面倒计时更短时自动压缩
local ANSWER_DELAY_MIN = 5
local ANSWER_DELAY_MAX = 10

-- 解析题目：服务器把正解藏在 Style/Tone/Shade + Id 十六进制里
local function BuildCandidates(payload)
	local opts = payload.Options
	local cands = {}
	if type(opts) ~= "table" then return cands end

	local keys = {}
	for k in pairs(opts) do
		if type(k) == "number" then keys[#keys + 1] = k end
	end
	table.sort(keys)
	local n = #keys
	if n == 0 then return cands end

	local function add(k)
		if type(k) ~= "number" or k < 1 or k > n then return end
		if opts[k] == nil then return end
		for _, existed in ipairs(cands) do
			if existed == k then return end
		end
		cands[#cands + 1] = k
	end

	local id = payload.Id
	if type(id) == "string" and #id >= 12 then
		local style = tonumber(payload.Style)
		local tone = tonumber(payload.Tone)
		local shade = tonumber(payload.Shade)

		-- 与客户端同一套位移公式
		if style then
			local h = tonumber(string.sub(id, 1, 1), 16) or 0
			add((style - 1 - (h % 4)) % 4 + 1)
		end
		if shade then
			local a = tonumber(string.sub(id, 3, 3), 16) or 0
			local b = tonumber(string.sub(id, 12, 12), 16) or 0
			add((shade - 1 - ((a + b + 2) % n)) % n + 1)
		elseif tone then
			local last = tonumber(string.sub(id, -1), 16) or 0
			add((tone - 1 - (last % n)) % n + 1)
		end
	end

	-- 显示值和 Target 完全一致的那个（最常见的情况就是它）
	local target = payload.Target
	if target ~= nil then
		for _, k in ipairs(keys) do
			if tostring(opts[k]) == tostring(target) then add(k) end
		end
	end

	-- 兜底：全部候选，配合 Tries 逐个试
	for _, k in ipairs(keys) do add(k) end
	return cands
end

local function SendAnswer(reason)
	if not AntiMacroRemote or not AM.id then return end
	local key = AM.cands[AM.idx]
	if not key then return end
	AM.idx = AM.idx + 1
	AM.sentAt = os.clock()
	AM.waiting = true
	AntiMacroRemote:FireServer("Answer", AM.id, key)
	PushLog(string.format("[反反宏] 作答 #%s -> 选项 %d（%s）", tostring(AM.id), key, reason or ""))
end

if AntiMacroRemote then
	pcall(function()
	AntiMacroRemote.OnClientEvent:Connect(function(kind, data)
		if not Aux.antiAntiMacro then return end

		if kind == "Check" and type(data) == "table" then
			if AM.id ~= data.Id then
				AM.id = data.Id
				AM.cands = BuildCandidates(data)
				AM.idx = 1
				AM.tries = tonumber(data.Tries) or 3
				PushLog(string.format("[反反宏] 新题 #%s，候选 %d 个", tostring(AM.id), #AM.cands))
			elseif AM.waiting or os.clock() - AM.sentAt < 1.5 then
				return -- 已经答过，等服务器回执，别重复烧次数
			end

			-- 严格 5~10 秒随机作答，不受题面倒计时影响
			local delay = ANSWER_DELAY_MIN + math.random() * (ANSWER_DELAY_MAX - ANSWER_DELAY_MIN)
			local myId = AM.id
			task.spawn(function()
				task.wait(delay) -- 别秒答，留点人味
				if Aux.antiAntiMacro and AM.id == myId then
					SendAnswer("首答")
				end
			end)

		elseif kind == "Wrong" then
			AM.waiting = false
			task.wait(0.4 + math.random() * 0.4)
			if Aux.antiAntiMacro and AM.idx <= #AM.cands and (AM.idx - 1) < AM.tries then
				SendAnswer("换一个重试")
			else
				PushLog("[反反宏] 本题候选用完，等下一题")
			end

		elseif kind == "Passed" then
			PushLog("[反反宏] 通过")
			AM.id = nil
			AM.waiting = false

		elseif kind == "Locked" then
			local secs = tonumber(data and data.Seconds) or 0
			PushLog(string.format("[反反宏] 被锁 %d 秒", secs))
		end
	end)
	end)
end

-- 被 Paused 时自动请求验证，等价于人类去点那条横幅
task.spawn(function()
	while getgenv().TwdAuxState == Aux do
		task.wait(3)
		if AntiMacroRemote and Aux.antiAntiMacro then
			local paused = LocalPlayer:GetAttribute("RewardsPaused") == true
			local blockedUntil = tonumber(LocalPlayer:GetAttribute("RewardsBlockedUntil")) or 0
			local blocked = blockedUntil > 0 and (blockedUntil - workspace:GetServerTimeNow()) > 0
			if paused and not blocked then
				AntiMacroRemote:FireServer("Open")
				PushLog("[反反宏] 检测到暂停，已请求验证")
				task.wait(8)
			end
		end
	end
end)

-- ==========================================
-- 自动技能
-- ==========================================
AuxTab:CreateSection("自动使用技能")

local abilityStatusLabel = AuxTab:CreateLabel("自动使用技能: " .. (Aux.autoAbility and "开启" or "关闭"))

AuxTab:CreateToggle({
    Name = "启用自动使用技能",
    CurrentValue = Aux.autoAbility,
    Callback = function(value)
        Aux.autoAbility = value
        abilityStatusLabel:Set("自动使用技能: " .. (value and "开启" or "关闭"))
        PushLog("自动使用技能: " .. (value and "开启" or "关闭"))
        SaveAuxConfig()
        if value and next(AbilityByTower) == nil then
            StartSkillLearning(60)
        end
    end,
})

AuxTab:CreateButton({
    Name = "学习技能（点完手动按一次塔技能）",
    Callback = function() StartSkillLearning(60) end,
})

pcall(function()
    AuxTab:CreateSlider({
        Name = "技能使用间隔(秒)",
        Range = { 1, 15 },
        Increment = 1,
        CurrentValue = Aux.abilityInterval,
        Callback = function(value)
            Aux.abilityInterval = value
            SaveAuxConfig()
        end,
    })
end)

if Aux.autoAbility then
    task.defer(RefreshSkillCapture)
end

-- ==========================================
-- 3. 自动拾取（全物品版）
-- ==========================================
AuxTab:CreateSection("自动拾取")

local pickupStatusLabel = AuxTab:CreateLabel("自动拾取: " .. (Aux.autoPickup and "开启" or "关闭"))

-- ================= 配置区 =================
local teleportDelay = 0.6 -- 必须大于 0.5 秒，因为源码要求停留 0.5 秒才会自动发包
-- ==========================================

-- 每轮重取掉落文件夹
local itemDropsFolder

local function getNearestDrop()
    local nearestDrop = nil
    local shortestDist = math.huge
    local char = LocalPlayer.Character

    if not char or not char:FindFirstChild("HumanoidRootPart") then return nil end
    local myPos = char.HumanoidRootPart.Position

    -- 遍历客户端生成的 ItemDrops 文件夹
    for _, drop in ipairs(itemDropsFolder:GetChildren()) do
        if drop:IsA("Model") or drop:IsA("BasePart") then
            local dropPos
            if drop:IsA("BasePart") then
                dropPos = drop.Position
            elseif drop:IsA("Model") then
                local success, pivot = pcall(function() return drop:GetPivot() end)
                if success then dropPos = pivot.Position end
            end

            if dropPos then
                local dist = (dropPos - myPos).Magnitude
                -- 找最近的物品
                if dist < shortestDist then
                    shortestDist = dist
                    nearestDrop = { instance = drop, position = dropPos, name = drop.Name }
                end
            end
        end
    end
    return nearestDrop
end

AuxTab:CreateToggle({
    Name = "启用自动拾取",
    CurrentValue = Aux.autoPickup,
    Callback = function(value)
        Aux.autoPickup = value
        pickupStatusLabel:Set("自动拾取: " .. (value and "开启" or "关闭"))
        PushLog("自动拾取: " .. (value and "开启" or "关闭"))
        SaveAuxConfig()
    end,
})

-- 启动独立线程执行主循环
task.spawn(function()
    local pickErrCount = 0
    while getgenv().TwdAuxState == Aux do
        task.wait(0.1) -- 基础循环间隔，防止卡死
        if not Aux.autoPickup then
            pickErrCount = 0
            continue
        end

        -- 整个循环体包一层 pcall：换图瞬间 ItemDrops 被销毁、角色重生、
        -- 掉落物中途消失都会抛错。不接住的话这条线程会静默死掉，
        -- 开关还显示"开启"，但再也不会捡任何东西。
        local ok, err = pcall(function()
            itemDropsFolder = workspace:FindFirstChild("ItemDrops")
            if not itemDropsFolder then return end

            local char = LocalPlayer.Character
            if not char or not char:FindFirstChild("HumanoidRootPart") then return end

            local nearest = getNearestDrop()
            if not nearest then return end

            local hrp = char.HumanoidRootPart
            if not hrp or not hrp.Parent then return end

            local dist = (nearest.position - hrp.Position).Magnitude
            -- 如果距离大于 5 格，直接瞬移过去
            if dist > 5 then
                -- 瞬移到物品上方
                hrp.CFrame = CFrame.new(nearest.position + Vector3.new(0, 2.5, 0))
            end

            -- 核心：停在这里等待 0.6 秒
            -- 靠近时游戏会自动发 Pickup
            task.wait(teleportDelay)
        end)

        if ok then
            pickErrCount = 0
        else
            pickErrCount = pickErrCount + 1
            -- 第一次必记，之后每 60 次记一条，别刷爆日志栏
            if pickErrCount == 1 or pickErrCount % 60 == 0 then
                PushLog("[拾取] 循环异常已跳过: " .. tostring(err))
            end
            task.wait(0.5) -- 出错后放慢，避免空转刷屏
        end
    end
end)

-- 自动技能主循环
task.spawn(function()
    local lastUse = {}      -- 上次成功释放的时间
    local busy = {}         -- 正在等服务器返回的塔
    local lastErrLog = {}   -- 上次打失败日志的时间（节流用）
    local scanErrCount = 0
    local RETRY_DELAY = 1.5 -- 失败后多久再试

    while getgenv().TwdAuxState == Aux do
        task.wait(0.25)
        if not Aux.autoAbility or not RequestTowerAbility then
            scanErrCount = 0
            continue
        end

        local okScan, scanErr = pcall(function()
            if State:GetWave() < 1 or State:IsMatchOver() then return end

            local interval = tonumber(Aux.abilityInterval) or 2
            local now = os.clock()
            local request = RequestTowerAbility

            for _, towerConfig in ipairs(SharedTowerData:GetChildren()) do
                if towerConfig:GetAttribute("Owner") == LocalPlayer.Name then
                    local towerName = towerConfig:GetAttribute("TowerName")
                    local abilityName = towerName and AbilityByTower[towerName]
                    if abilityName then
                        local uniqueId = towerConfig.Name
                        -- 从没释放过（nil）时立即放，而不是等 os.clock() 攒够 interval
                        if not busy[uniqueId] and (now - (lastUse[uniqueId] or -math.huge)) >= interval then
                            busy[uniqueId] = true
                            -- InvokeServer 是同步阻塞的：串在扫描循环里会让每座塔
                            -- 依次等待服务器返回，整个周期被拉长，间隔完全失控。
                            -- 扔进独立线程，扫描循环只管派发。
                            task.spawn(function()
                                local ok, err = pcall(function()
                                    request:InvokeServer(uniqueId, abilityName)
                                end)
                                busy[uniqueId] = nil
                                if ok then
                                    lastUse[uniqueId] = os.clock()
                                    lastErrLog[uniqueId] = nil
                                else
                                    -- 失败不记成"已使用"，RETRY_DELAY 秒后重试
                                    lastUse[uniqueId] = os.clock() + RETRY_DELAY - interval
                                    local t = os.clock()
                                    if not lastErrLog[uniqueId] or t - lastErrLog[uniqueId] > 15 then
                                        lastErrLog[uniqueId] = t
                                        PushLog("[技能] " .. tostring(towerName) .. " 释放失败: " .. tostring(err))
                                    end
                                end
                            end)
                        end
                    end
                end
            end

            for uniqueId in pairs(lastUse) do
                if not SharedTowerData:FindFirstChild(uniqueId) then
                    lastUse[uniqueId] = nil
                    busy[uniqueId] = nil
                    lastErrLog[uniqueId] = nil
                end
            end
        end)

        if not okScan then
            scanErrCount = scanErrCount + 1
            if scanErrCount == 1 or scanErrCount % 60 == 0 then
                PushLog("[技能] 扫描异常: " .. tostring(scanErr))
            end
            task.wait(1) -- 出错后放慢，别空转
        end
    end
end)

-- ==========================================
-- 画质
-- ==========================================
local GfxTab = Window:CreateTab("画质", nil)

local GfxConfig = {
    enabled = false,   -- 低画质总开关状态（会记进配置文件）
    autoApply = false,
    enemyEnabled = false,
    enemyMode = "hide",
    enemyHideBars = true,
    enemyContainer = "",
    dmgEnabled = true,
    quality = 1,
    fps = 60,
    removeTextures = true,
    removeEffects = true,
    removeShadows = true,
    removeLights = false,
    fullbright = true,
}

local GfxConfigFile = MacroFolder .. "/twd_gfx_config.json"
local GfxLighting = game:GetService("Lighting")
local GfxStore = {
    decals = {}, effects = {}, castShadow = {}, lights = {},
    post = {}, atm = {}, lighting = nil, quality = nil, fps = nil,
    applied = false, scanning = false,
}
for _, t in ipairs({ GfxStore.decals, GfxStore.effects, GfxStore.castShadow, GfxStore.lights }) do
    setmetatable(t, { __mode = "k" })
end

local function LoadGfxConfig()
    local ok, content = pcall(readfile, GfxConfigFile)
    if not ok or not content then return end
    local ok2, data = pcall(function() return HttpService:JSONDecode(content) end)
    if ok2 and type(data) == "table" then
        for k, v in pairs(GfxConfig) do
            if type(data[k]) == type(v) then GfxConfig[k] = data[k] end
        end
    end
end

local function SaveGfxConfig()
    local ok, json = pcall(function() return HttpService:JSONEncode(GfxConfig) end)
    if ok then pcall(writefile, GfxConfigFile, json) end
end

local function GfxSetQuality(q)
    q = math.clamp(tonumber(q) or 1, 1, 10)
    local name = "Level0" .. q
    pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel[name] end)
    pcall(function() settings().Rendering.EditQualityLevel = Enum.QualityLevel[name] end)
end

local function GfxProcessOne(d)
    if not GfxStore.applied then return end
    if d:IsA("ParticleEmitter") or d:IsA("Trail") or d:IsA("Beam")
        or d:IsA("Smoke") or d:IsA("Fire") or d:IsA("Sparkles") then
        if GfxConfig.removeEffects and d.Enabled then
            GfxStore.effects[d] = true
            pcall(function() d.Enabled = false end)
        end
    elseif (d:IsA("Decal") or d:IsA("Texture")) and GfxConfig.removeTextures then
        local t = d.Transparency
        if t < 1 then
            GfxStore.decals[d] = t
            pcall(function() d.Transparency = 1 end)
        end
    elseif d:IsA("BasePart") then
        if GfxConfig.removeShadows and d.CastShadow then
            GfxStore.castShadow[d] = true
            pcall(function() d.CastShadow = false end)
        end
        if d:IsA("MeshPart") then
            pcall(function() d.RenderFidelity = Enum.RenderFidelity.Performance end)
        end
    elseif d:IsA("Light") and GfxConfig.removeLights then
        if d.Enabled then
            GfxStore.lights[d] = true
            pcall(function() d.Enabled = false end)
        end
    end
end

local GfxConnection
local GfxLightConnection
local gfxToggle
local gfxSyncing = false

local function SyncGfxToggle(value)
    if not gfxToggle or gfxSyncing then return end
    gfxSyncing = true
    pcall(function() gfxToggle:Set(value) end)
    gfxSyncing = false
end

local function ApplyGfx(level)
    if level then GfxConfig.quality = level; SaveGfxConfig() end
    GfxSetQuality(GfxConfig.quality)

    if not GfxStore.lighting then
        local ok, q = pcall(function() return settings().Rendering.QualityLevel end)
        if ok then GfxStore.quality = q end
        GfxStore.lighting = {
            GlobalShadows = GfxLighting.GlobalShadows,
            Brightness = GfxLighting.Brightness,
            Ambient = GfxLighting.Ambient,
            OutdoorAmbient = GfxLighting.OutdoorAmbient,
            FogEnd = GfxLighting.FogEnd,
            EnvironmentDiffuseScale = GfxLighting.EnvironmentDiffuseScale,
            EnvironmentSpecularScale = GfxLighting.EnvironmentSpecularScale,
        }
        pcall(function()
            GfxLighting.EnvironmentDiffuseScale = 0
            GfxLighting.EnvironmentSpecularScale = 0
            GfxLighting.FogEnd = 100000
        end)
        if GfxConfig.removeShadows then
            pcall(function() GfxLighting.GlobalShadows = false end)
        end
        if GfxConfig.fullbright then
            pcall(function()
                GfxLighting.Brightness = 2
                GfxLighting.Ambient = Color3.fromRGB(178, 178, 178)
                GfxLighting.OutdoorAmbient = Color3.fromRGB(178, 178, 178)
            end)
        end
        for _, v in ipairs(GfxLighting:GetChildren()) do
            if v:IsA("PostEffect") then
                GfxStore.post[v] = v.Enabled
                pcall(function() v.Enabled = false end)
            elseif v:IsA("Atmosphere") then
                GfxStore.atm[v] = v.Density
                pcall(function() v.Density = 0 end)
            end
        end
    end

    local terrain = workspace:FindFirstChildOfClass("Terrain")
    if terrain then
        pcall(function()
            terrain.WaterWaveSize = 0
            terrain.WaterWaveSpeed = 0
        end)
    end

    if not GfxStore.fps then
        local ok, cap = pcall(function() return getfpscap() end)
        if ok then GfxStore.fps = cap end
    end
    if setfpscap and GfxConfig.fps and GfxConfig.fps > 0 then pcall(setfpscap, GfxConfig.fps) end

    if GfxConnection then GfxConnection:Disconnect() end
    GfxStore.applied = true
    GfxConnection = TrackConnection(workspace.DescendantAdded:Connect(function(d)
        if GfxStore.applied then pcall(GfxProcessOne, d) end
    end))

    if GfxLightConnection then GfxLightConnection:Disconnect() end
    GfxLightConnection = TrackConnection(GfxLighting.DescendantAdded:Connect(function(v)
        if not GfxStore.applied then return end
        pcall(function()
            if v:IsA("PostEffect") then
                if GfxStore.post[v] == nil then GfxStore.post[v] = v.Enabled end
                v.Enabled = false
            elseif v:IsA("Atmosphere") then
                if GfxStore.atm[v] == nil then GfxStore.atm[v] = v.Density end
                v.Density = 0
            end
        end)
    end))

    if not GfxStore.scanning then
        GfxStore.scanning = true
        task.spawn(function()
            local list = workspace:GetDescendants()
            for i = 1, #list, 1200 do
                local stop = math.min(i + 1199, #list)
                for j = i, stop do
                    pcall(GfxProcessOne, list[j])
                end
                task.wait()
            end
            GfxStore.scanning = false
        end)
    end
    GfxConfig.enabled = true
    SaveGfxConfig()
    SyncGfxToggle(true)
    PushLog("画质: 已应用 (等级 " .. tostring(GfxConfig.quality) .. ", " .. (GfxConfig.fps > 0 and (GfxConfig.fps .. " FPS") or "帧率不改") .. ")")
end

local function RestoreGfx()
    GfxStore.applied = false
    GfxStore.scanning = false
    if GfxConnection then GfxConnection:Disconnect(); GfxConnection = nil end
    if GfxLightConnection then GfxLightConnection:Disconnect(); GfxLightConnection = nil end

    for d, t in pairs(GfxStore.decals) do pcall(function() d.Transparency = t end) end
    for d in pairs(GfxStore.effects) do pcall(function() d.Enabled = true end) end
    for d in pairs(GfxStore.castShadow) do pcall(function() d.CastShadow = true end) end
    for d in pairs(GfxStore.lights) do pcall(function() d.Enabled = true end) end
    for d, e in pairs(GfxStore.post) do pcall(function() d.Enabled = e end) end
    for d, den in pairs(GfxStore.atm) do pcall(function() d.Density = den end) end

    local L = GfxStore.lighting
    if L then
        pcall(function()
            GfxLighting.GlobalShadows = L.GlobalShadows
            GfxLighting.Brightness = L.Brightness
            GfxLighting.Ambient = L.Ambient
            GfxLighting.OutdoorAmbient = L.OutdoorAmbient
            GfxLighting.FogEnd = L.FogEnd
            GfxLighting.EnvironmentDiffuseScale = L.EnvironmentDiffuseScale
            GfxLighting.EnvironmentSpecularScale = L.EnvironmentSpecularScale
        end)
        GfxStore.lighting = nil
    end
    if GfxStore.quality then
        pcall(function() settings().Rendering.QualityLevel = GfxStore.quality end)
        GfxStore.quality = nil
    end
    if setfpscap and GfxStore.fps then pcall(setfpscap, GfxStore.fps) end
    GfxStore.fps = nil
    GfxConfig.enabled = false
    SaveGfxConfig()
    SyncGfxToggle(false)
    PushLog("画质: 已还原")
end

LoadGfxConfig()

GfxTab:CreateSection("一键切换")
gfxToggle = GfxTab:CreateToggle({
    Name = "低画质总开关",
    CurrentValue = GfxStore.applied,
    Callback = function(value)
        if gfxSyncing then return end
        if value then ApplyGfx() else RestoreGfx() end
    end,
})
GfxTab:CreateButton({ Name = "应用低画质 (等级1)", Callback = function() ApplyGfx(1) end })
GfxTab:CreateButton({ Name = "应用中等画质 (等级4)", Callback = function() ApplyGfx(4) end })
GfxTab:CreateButton({ Name = "还原画质", Callback = function() RestoreGfx() end })

GfxTab:CreateSection("细项（改完要再点上面的应用按钮）")
GfxTab:CreateToggle({ Name = "去掉贴图/贴花", CurrentValue = GfxConfig.removeTextures, Callback = function(v) GfxConfig.removeTextures = v; SaveGfxConfig() end })
GfxTab:CreateToggle({ Name = "去掉粒子/光束/火焰", CurrentValue = GfxConfig.removeEffects, Callback = function(v) GfxConfig.removeEffects = v; SaveGfxConfig() end })
GfxTab:CreateToggle({ Name = "关阴影", CurrentValue = GfxConfig.removeShadows, Callback = function(v) GfxConfig.removeShadows = v; SaveGfxConfig() end })
GfxTab:CreateToggle({ Name = "去掉点光源(夜里会变暗)", CurrentValue = GfxConfig.removeLights, Callback = function(v) GfxConfig.removeLights = v; SaveGfxConfig() end })
GfxTab:CreateToggle({ Name = "提亮环境", CurrentValue = GfxConfig.fullbright, Callback = function(v) GfxConfig.fullbright = v; SaveGfxConfig() end })
GfxTab:CreateSlider({
    Name = "帧率上限",
    Range = { 30, 240 },
    Increment = 30,
    CurrentValue = GfxConfig.fps,
    Callback = function(v)
        GfxConfig.fps = v
        SaveGfxConfig()
        if setfpscap and v > 0 then pcall(setfpscap, v) end
    end,
})
GfxTab:CreateToggle({
    Name = "载入脚本时自动应用",
    CurrentValue = GfxConfig.autoApply,
    Callback = function(v)
        GfxConfig.autoApply = v
        SaveGfxConfig()
        if v then ApplyGfx() end
    end,
})

if GfxConfig.autoApply or GfxConfig.enabled then
    task.defer(ApplyGfx)
end


-- ==========================================
-- 敌人 / 飘字
-- ==========================================
local EnemyStore = { handled = {}, parent = {}, parts = {}, effects = {}, bars = {} }
for _, t in ipairs({ EnemyStore.handled, EnemyStore.parent, EnemyStore.parts, EnemyStore.effects, EnemyStore.bars }) do
    setmetatable(t, { __mode = "k" })
end

local DmgStore = setmetatable({}, { __mode = "k" })
local AllBoardStore = setmetatable({}, { __mode = "k" })
local dmgAllMode = false
local enemyConn

local function FindEnemyContainer()
    local name = GfxConfig.enemyContainer
    if name and name ~= "" then
        local direct = workspace:FindFirstChild(name)
        if direct then return direct end
        local ok, found = pcall(function() return workspace:FindFirstChild(name, true) end)
        if ok and found then return found end
    end
    for _, c in ipairs(workspace:GetChildren()) do
        if (c:IsA("Folder") or c:IsA("Model")) and string.find(string.lower(c.Name), "enem", 1, true) then
            return c
        end
    end
    return nil
end

local function RestoreEnemies(silent)
    if enemyConn then enemyConn:Disconnect(); enemyConn = nil end
    for model, parent in pairs(EnemyStore.parent) do
        if parent then pcall(function() model.Parent = parent end) end
    end
    for d, t in pairs(EnemyStore.parts) do pcall(function() d.LocalTransparencyModifier = t end) end
    for d in pairs(EnemyStore.effects) do pcall(function() d.Enabled = true end) end
    for d in pairs(EnemyStore.bars) do pcall(function() d.Enabled = true end) end
    table.clear(EnemyStore.handled)
    table.clear(EnemyStore.parent)
    table.clear(EnemyStore.parts)
    table.clear(EnemyStore.effects)
    table.clear(EnemyStore.bars)
    if not silent then PushLog("敌人显示: 模型已还原") end
end

local function ApplyEnemyModel(model)
    if not GfxConfig.enemyEnabled or not model or not model.Parent then return end
    if EnemyStore.handled[model] then return end
    EnemyStore.handled[model] = true

    if GfxConfig.enemyMode == "detach" then
        EnemyStore.parent[model] = model.Parent
        pcall(function() model.Parent = nil end)
        return
    end

    for _, d in ipairs(model:GetDescendants()) do
        if d:IsA("BasePart") then
            EnemyStore.parts[d] = d.LocalTransparencyModifier
            pcall(function() d.LocalTransparencyModifier = 1 end)
        elseif d:IsA("ParticleEmitter") or d:IsA("Trail") or d:IsA("Beam") then
            if d.Enabled then
                EnemyStore.effects[d] = true
                pcall(function() d.Enabled = false end)
            end
        elseif d:IsA("BillboardGui") and GfxConfig.enemyHideBars then
            if d.Enabled then
                EnemyStore.bars[d] = true
                pcall(function() d.Enabled = false end)
            end
        end
    end
end

local function HookEnemies()
    RestoreEnemies(true)
    local container = FindEnemyContainer()
    if not container then
        PushLog("敌人显示: 没找到敌人容器，请在输入框填容器名再开开关")
        return
    end
    PushLog("敌人显示: 容器 = " .. container:GetFullName())
    for _, c in ipairs(container:GetChildren()) do
        pcall(ApplyEnemyModel, c)
    end
    if enemyConn then enemyConn:Disconnect() end
    enemyConn = TrackConnection(container.DescendantAdded:Connect(function(d)
        if not GfxConfig.enemyEnabled then return end
        local model
        if d:IsA("Model") then
            model = d
        else
            model = d:FindFirstAncestorOfClass("Model")
        end
        if model and model.Parent == container then
            pcall(ApplyEnemyModel, model)
        end
    end))
end

-- ---------- 伤害飘字 ----------
local function LooksLikeNumber(txt)
    if not txt or txt == "" then return false end
    local cleaned = txt:gsub("[%s,%.%%]+", "")
    cleaned = cleaned:gsub("^[%+%-]", "")
    return cleaned ~= "" and cleaned:match("^%d+$") ~= nil
end

local function NameLooksDamage(name)
    if not name then return false end
    local n = string.lower(name)
    return string.find(n, "damage", 1, true) ~= nil
        or string.find(n, "dmg", 1, true) ~= nil
        or string.find(n, "floating", 1, true) ~= nil
        or string.find(n, "hittext", 1, true) ~= nil
        or string.find(n, "number", 1, true) ~= nil
end

local function CollectNumberLabels(gui)
    local labels = {}
    for _, d in ipairs(gui:GetDescendants()) do
        if d:IsA("TextLabel") or d:IsA("TextButton") then
            if LooksLikeNumber(d.Text) or NameLooksDamage(d.Name) then
                table.insert(labels, d)
            end
        end
    end
    return labels
end

local function TryHideDamage(obj)
    if not GfxConfig.dmgEnabled then return end
    local isGui = obj:IsA("BillboardGui") or obj:IsA("SurfaceGui")
    if not isGui and not (obj:IsA("TextLabel") or obj:IsA("TextButton")) then return end
    local gui = obj
    if not isGui then
        gui = obj:FindFirstAncestorOfClass("BillboardGui") or obj:FindFirstAncestorOfClass("SurfaceGui")
    end
    if not gui or DmgStore[gui] ~= nil then return end
    local labels = CollectNumberLabels(gui)
    if #labels > 0 or NameLooksDamage(gui.Name) then
        DmgStore[gui] = { orig = gui.Enabled, labels = labels }
        pcall(function() gui.Enabled = false end)
    end
end

local function DamageEntryStillNumber(entry)
    if #entry.labels == 0 then return true end
    for _, l in ipairs(entry.labels) do
        if l and l.Parent and (LooksLikeNumber(l.Text) or NameLooksDamage(l.Name)) then
            return true
        end
    end
    return false
end

local function RestoreDamage(silent)
    for gui, entry in pairs(DmgStore) do
        pcall(function() gui.Enabled = entry.orig end)
    end
    table.clear(DmgStore)
    if not silent then PushLog("伤害飘字: 已还原") end
end

local function HideAllBillboards()
    dmgAllMode = true
    local count = 0
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("BillboardGui") and d.Enabled and AllBoardStore[d] == nil then
            AllBoardStore[d] = d.Enabled
            pcall(function() d.Enabled = false end)
            count = count + 1
        end
    end
    PushLog("飘字: 已全隐藏 " .. count .. " 个 BillboardGui")
end

local function RestoreAllBillboards()
    dmgAllMode = false
    local count = 0
    for gui, orig in pairs(AllBoardStore) do
        pcall(function() gui.Enabled = orig end)
        count = count + 1
    end
    table.clear(AllBoardStore)
    PushLog("飘字: 已还原 " .. count .. " 个")
end

TrackConnection(workspace.DescendantAdded:Connect(function(d)
    pcall(function()
        if GfxConfig.dmgEnabled then TryHideDamage(d) end
        if dmgAllMode and d:IsA("BillboardGui") and d.Enabled and AllBoardStore[d] == nil then
            AllBoardStore[d] = d.Enabled
            d.Enabled = false
        end
    end)
end))

task.spawn(function()
    task.wait(1)
    if not GfxConfig.dmgEnabled then return end
    local hidden = 0
    for _, d in ipairs(workspace:GetDescendants()) do
        if d:IsA("BillboardGui") or d:IsA("SurfaceGui") then
            TryHideDamage(d)
            if DmgStore[d] ~= nil then hidden = hidden + 1 end
        end
    end
    if hidden > 0 then PushLog("伤害飘字: 初次扫描隐藏 " .. hidden .. " 个") end
end)

task.spawn(function()
    while getgenv().UnifiedMacroState == State do
        task.wait(0.6)
        if not dmgAllMode and not GfxConfig.dmgEnabled and next(DmgStore) == nil then
            continue
        end
        pcall(function()
            if dmgAllMode then
                for gui in pairs(AllBoardStore) do
                    if not gui.Parent then
                        AllBoardStore[gui] = nil
                    elseif gui.Enabled then
                        gui.Enabled = false
                    end
                end
            end
            if not GfxConfig.dmgEnabled then
                if next(DmgStore) ~= nil then RestoreDamage(true) end
            else
                for gui, entry in pairs(DmgStore) do
                    if not gui.Parent then
                        DmgStore[gui] = nil
                    elseif DamageEntryStillNumber(entry) then
                        if gui.Enabled then gui.Enabled = false end
                    else
                        pcall(function() gui.Enabled = entry.orig end)
                        DmgStore[gui] = nil
                    end
                end
            end
        end)
    end
end)

GfxTab:CreateSection("敌人模型 / 伤害飘字（只影响你本地画面）")
GfxTab:CreateToggle({
    Name = "隐藏/移除敌人模型",
    CurrentValue = GfxConfig.enemyEnabled,
    Callback = function(v)
        GfxConfig.enemyEnabled = v
        SaveGfxConfig()
        if v then HookEnemies() else RestoreEnemies() end
    end,
})
GfxTab:CreateToggle({
    Name = "直接移出渲染（更省，可还原）",
    CurrentValue = GfxConfig.enemyMode == "detach",
    Callback = function(v)
        GfxConfig.enemyMode = v and "detach" or "hide"
        SaveGfxConfig()
        if GfxConfig.enemyEnabled then HookEnemies() end
    end,
})
GfxTab:CreateToggle({
    Name = "隐藏敌人血条/名字",
    CurrentValue = GfxConfig.enemyHideBars,
    Callback = function(v)
        GfxConfig.enemyHideBars = v
        SaveGfxConfig()
        if GfxConfig.enemyEnabled then HookEnemies() end
    end,
})
GfxTab:CreateToggle({
    Name = "隐藏伤害飘字（纯数字）",
    CurrentValue = GfxConfig.dmgEnabled,
    Callback = function(v)
        GfxConfig.dmgEnabled = v
        SaveGfxConfig()
        if not v then RestoreDamage() end
    end,
})
GfxTab:CreateButton({
    Name = "全隐藏飘字（测试，血条名字都会没）",
    Callback = function() HideAllBillboards() end,
})
GfxTab:CreateButton({
    Name = "还原全部飘字",
    Callback = function() RestoreAllBillboards(); RestoreDamage() end,
})
GfxTab:CreateInput({
    Name = "敌人容器名",
    CurrentValue = GfxConfig.enemyContainer,
    PlaceholderText = "留空=自动查找（名字含 enem）",
    RemoveTextAfterFocusLost = false,
    Callback = function(text)
        GfxConfig.enemyContainer = text or ""
        SaveGfxConfig()
        if GfxConfig.enemyEnabled then HookEnemies() end
    end,
})
GfxTab:CreateButton({
    Name = "检测敌人容器（看日志）",
    Callback = function()
        local found = {}
        for _, c in ipairs(workspace:GetChildren()) do
            if c:IsA("Folder") or c:IsA("Model") then
                local lower = string.lower(c.Name)
                local looksEnemy = string.find(lower, "enem", 1, true)
                    or string.find(lower, "unit", 1, true)
                    or string.find(lower, "monster", 1, true)
                local hasHumanoid = c:FindFirstChildOfClass("Humanoid") ~= nil
                if looksEnemy or hasHumanoid then
                    table.insert(found, c.Name)
                end
            end
        end
        if #found == 0 then
            PushLog("敌人容器检测: workspace 下没找到像容器的对象")
        else
            PushLog("敌人容器候选: " .. table.concat(found, ", "))
        end
        local numbers = 0
        for _, d in ipairs(workspace:GetDescendants()) do
            if (d:IsA("BillboardGui") or d:IsA("SurfaceGui")) and d.Enabled then
                if #CollectNumberLabels(d) > 0 or NameLooksDamage(d.Name) then
                    numbers = numbers + 1
                end
            end
        end
        PushLog("当前可见数字飘字 GUI: " .. numbers .. " 个")
    end,
})

if GfxConfig.enemyEnabled then
    task.defer(HookEnemies)
end

PushLog("附加功能已加载（反反宏 / 自动拾取 / 自动使用技能在「辅助功能」页，画质在「画质」页）")
