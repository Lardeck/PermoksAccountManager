local addonName, PermoksAccountManager = ...
PermoksAccountManager.modules = {}

local accountsPrefix = "PAM_ACCOUNTS"
local OFFLINE_COOLDOWN = 15 * 60

local requestedAccepts = {}
local requestedSyncs = {}
local activeTargets = {}
local pendingUpdates = {}

local function MarkAccountOffline(accountName)
	activeTargets[accountName] = nil
	PermoksAccountManager.db.global.accountRetryAfter[accountName] = GetServerTime() + OFFLINE_COOLDOWN
end

local function RecordAccountContact(accountName, sender)
	local pending = pendingUpdates[accountName]

	PermoksAccountManager.db.global.accountRetryAfter[accountName] = nil
	activeTargets[accountName] = sender
	pendingUpdates[accountName] = nil

	return pending
end

local function GetCharacterName(altData, realm)
	if PermoksAccountManager.isForever then
		return NameUtil.GetFullNameWithoutRealm(altData.name, altData.realm)
	end
	return altData.realm and altData.realm ~= realm and altData.name .. "-" .. altData.realm or altData.name
end

local function GetOnlineGUIDs()
	local onlineGUIDs = {}

	if IsInGuild() then
		for i = 1, GetNumGuildMembers() do
			local _, _, _, _, _, _, _, _, isOnline, _, _, _, _, _, _, _, guid = GetGuildRosterInfo(i)
			if isOnline and guid then
				onlineGUIDs[guid] = true
			end
		end
	end

	for i = 1, BNGetNumFriends() do
		for j = 1, C_BattleNet.GetFriendNumGameAccounts(i) do
			local gameInfo = C_BattleNet.GetFriendGameAccountInfo(i, j)
			if gameInfo and gameInfo.isOnline and gameInfo.playerGuid then
				onlineGUIDs[gameInfo.playerGuid] = true
			end
		end
	end

	return onlineGUIDs
end

local function FindOnlineTargets()
	local db = PermoksAccountManager.db.global
	local found = {}
	local realm = GetNormalizedRealmName()
	local connectedRealms = not PermoksAccountManager.isForever and GetAutoCompleteRealms()
	local onlineGUIDs = GetOnlineGUIDs()
	local now = GetServerTime()

	for accountName, accountInfo in pairs(db.accounts) do
		if accountName ~= "main" and now >= (db.accountRetryAfter[accountName] or 0) and not pendingUpdates[accountName] then
			for altGUID, altData in pairs(accountInfo.data) do
				if PermoksAccountManager.isForever or altData.realm == realm or tContains(connectedRealms, altData.realm) then
					local characterName = GetCharacterName(altData, realm)
					local friendInfo = C_FriendList.GetFriendInfo(characterName)
					if onlineGUIDs[altGUID] or (friendInfo and friendInfo.connected) then
						found[accountName] = characterName
						activeTargets[accountName] = characterName
						db.accountRetryAfter[accountName] = nil
						break
					end
				end
			end
		end
	end

	return found
end

do
	local module = "accounts"
	local payload = {
		update = FindOnlineTargets,
		events = {
			["GUILD_ROSTER_UPDATE"] = FindOnlineTargets,
			["BN_FRIEND_INFO_CHANGED"] = FindOnlineTargets,
			["FRIENDLIST_UPDATE"] = FindOnlineTargets,
		},
	}
	PermoksAccountManager:AddModule(module, payload)
	PermoksAccountManager:RegisterComm(accountsPrefix, function(...)
		PermoksAccountManager:ProcessAccountMessage(...)
	end)
end

function PermoksAccountManager:ProcessAccountMessage(prefix, msg, channel, sender)
	local db = self.db.global
	local deserializedMsg = self:Deserialze(msg)
	if not deserializedMsg or not deserializedMsg.type or db.blockedCharacters[sender] then
		return
	end

	local msgType = deserializedMsg.type
	local accountName = db.synchedCharacters[sender]
	local pending

	if msgType == "syncrequest" then
		if accountName then
			pending = RecordAccountContact(accountName, sender)
		end

		requestedAccepts[sender] = true
		self:Print(sender, "requests a sync. Type |cff00ff00/pam accept name|r to accept it or |cff00ff00/pam block name|r to block it. Don't forget the realm if it's in the name.")
	elseif msgType == "syncaccepted" then
		if requestedSyncs[sender] then
			self:Print(sender, "accepted the sync request.")
			self:Print("Don't forget to use the 'Send Update' button if you add/remove characters afterwards.")

			self:SyncCharacter(sender)
			RecordAccountContact(db.synchedCharacters[sender], sender)

			if deserializedMsg.account then
				self:AddAccount(deserializedMsg.account, sender)
				self:SendAccountUpdate(sender, true)
			end
		else
			self:Print(sender, "tried to sync with you.")
		end
	else
		if not accountName then
			return
		end

		if msgType == "ping" then
			pending = RecordAccountContact(accountName, sender)
			self:SendInfo("pong", accountsPrefix, { type = "pong" }, "WHISPER", sender, true)
		elseif msgType == "pong" then
			pending = RecordAccountContact(accountName, sender)
		elseif msgType == "updateaccount" then
			if deserializedMsg.account then
				pending = RecordAccountContact(accountName, sender)
				self:AddAccount(deserializedMsg.account, sender)

				if deserializedMsg.login and not pending then
					self:SendAccountUpdate(sender)
				end
			end
		elseif msgType == "updatecharacter" then
			if deserializedMsg.guid and deserializedMsg.key and deserializedMsg.info ~= nil then
				pending = RecordAccountContact(accountName, sender)
				self:UpdateCharacter(sender, deserializedMsg.guid, deserializedMsg.key, deserializedMsg.info)
			end
		end
	end

	if pending then
		local message = { type = "updateaccount", account = db.accounts.main, login = pending.isLogin and 1 or nil }
		self:SendInfo("updateaccount", accountsPrefix, message, "WHISPER", sender, pending.isLogin, true)
	end
end

function PermoksAccountManager:GetNumAccounts()
	local numAccounts = 0
	for _ in pairs(PermoksAccountManager.db.global.accounts) do
		numAccounts = numAccounts + 1
	end

	return numAccounts
end

function PermoksAccountManager:RequestAccountSync(name, realm)
	if not name or name == "" or name == (self.isForever and NameUtil.GetUnmodifiedUnitFullName("player") or UnitName("player")) then
		return
	end
	if not self.isForever and realm and realm ~= "" then
		local connectedRealms = GetAutoCompleteRealms()
		if not tContains(connectedRealms, realm) then
			self:Print(realm, "is not a connected realm.")
			return
		end

		name = name .. "-" .. realm
	end

	if self.db.global.accounts[self.db.global.synchedCharacters[name]] then
		self:Print("You're already synced with that character. Account:", self.db.global.synchedCharacters[name])
		return
	end

	requestedSyncs[name] = true

	self:Print("Sending a sync request to:", name, realm or "")
	self:SendInfo("syncrequest", accountsPrefix, { type = "syncrequest" }, "WHISPER", name)
end

function PermoksAccountManager:AcceptSync(name)
	if not name then
		return
	end
	if not requestedAccepts[name] then
		self:Print(name, "is currently not requesting to sync.")
		return
	end

	self:SyncCharacter(name)
	RecordAccountContact(self.db.global.synchedCharacters[name], name)
	self:Print("Sync Accepted", name)

	local message = { type = "syncaccepted", account = self.db.global.accounts.main }
	self:SendInfo("syncaccepted", accountsPrefix, message, "WHISPER", name, true, true)
end

local function GetFreeAccountName()
	local start = 2
	local accountName = "account" .. start
	while PermoksAccountManager.db.global.accounts[accountName] or PermoksAccountManager.db.global.syncedAccountKeys[accountName] do
		start = start + 1
		accountName = "account" .. start
	end

	return accountName
end

function PermoksAccountManager:SyncCharacter(name)
	if self.db.global.synchedCharacters[name] then
		return
	end

	local accountName = GetFreeAccountName()
	self:Print("Syncing with character", name, "Account Name: ", accountName)

	self.db.global.syncedAccountKeys[accountName] = true
	self.db.global.synchedCharacters[name] = accountName
end

function PermoksAccountManager:BlockCharacter(name)
	if not name then
		return
	end
	self.db.global.options.blockedCharacters[name] = true
end

function PermoksAccountManager:RemoveOldAccountData(accountName)
	if not accountName then
		return
	end

	local db = self.db.global
	for characterName, oldAccountName in pairs(db.synchedCharacters) do
		if oldAccountName == accountName then
			db.synchedCharacters[characterName] = nil
		end
	end

	db.accounts[accountName] = nil
	db.accountRetryAfter[accountName] = nil
	activeTargets[accountName] = nil
	pendingUpdates[accountName] = nil
end

function PermoksAccountManager:AddAccount(account, name)
	local db = self.db.global
	local accountName = db.synchedCharacters[name]
	if not accountName then
		return
	end

	self:Print("Add/Update Account", accountName, ". Initiated by", name)

	local realm = GetNormalizedRealmName()
	for _, altData in pairs(account.data) do
		db.synchedCharacters[GetCharacterName(altData, realm)] = accountName
	end

	account.name = db.accounts[accountName] and db.accounts[accountName].name or accountName:gsub("^%l", string.upper)
	db.accounts[accountName] = account
	self:AddAccountToOptions(accountName)
	db.numAccounts = self:GetNumAccounts()
	FindOnlineTargets()
	self:UpdateAccountButtons()

	requestedAccepts[name] = nil
	requestedSyncs[name] = nil
end

function PermoksAccountManager:UnsyncAccount(accountKey)
	local db = self.db.global
	db.syncedAccountKeys[accountKey] = nil
	db.accountRetryAfter[accountKey] = nil
	activeTargets[accountKey] = nil
	pendingUpdates[accountKey] = nil

	for characterName, accountName in pairs(db.synchedCharacters) do
		if accountName == accountKey then
			db.synchedCharacters[characterName] = nil
		end
	end

	local accounts = db.accounts
	if self.managerFrame:IsShown() and self.account == accounts[accountKey] then
		self.managerFrame.accountButtons.main:Click()
	end
	accounts[accountKey] = nil
	db.numAccounts = self:GetNumAccounts()
	FindOnlineTargets()
	self:UpdateAccountButtons()
end

function PermoksAccountManager:SendAccountUpdate(name, force)
	if not force and self.db.global.numAccounts == 1 then
		return
	end

	local message = { type = "updateaccount", account = self.db.global.accounts.main }
	self:SendInfo("updateaccount", accountsPrefix, message, "WHISPER", name, force, force)
end

local function ProbeAccount(accountName, accountInfo, isLogin, missingTarget)
	if pendingUpdates[accountName] then
		return
	end

	local self = PermoksAccountManager
	local realm = GetNormalizedRealmName()
	local connectedRealms = not self.isForever and GetAutoCompleteRealms()
	local forcePing = isLogin or missingTarget ~= nil
	local hasCandidate, pinged = false, false

	for _, altData in pairs(accountInfo.data) do
		if self.isForever or altData.realm == realm or tContains(connectedRealms, altData.realm) then
			local name = GetCharacterName(altData, realm)
			if name ~= missingTarget then
				hasCandidate = true
				if self:SendInfo("ping", accountsPrefix, { type = "ping" }, "WHISPER", name, forcePing) then
					pinged = true
				end
			end
		end
	end

	if not hasCandidate then
		MarkAccountOffline(accountName)
		self:Print("Account Update failed: no reachable synced characters on", accountName)
		return
	end

	if not pinged then
		self:Print("Account Update failed: please wait before sending again.")
		return
	end

	local pending = { isLogin = isLogin }
	pendingUpdates[accountName] = pending
	activeTargets[accountName] = nil

	self:Print("Searching for online character on", accountName, "...")
	C_Timer.After(3, function()
		if pendingUpdates[accountName] == pending then
			pendingUpdates[accountName] = nil
			MarkAccountOffline(accountName)
			self:Print("Account Update failed: no online character responded on", accountName)
		end
	end)
end

function PermoksAccountManager:AccountTargetNotFound(target)
	local db = self.db.global
	local accountName = db.synchedCharacters[target]
	if activeTargets[accountName] == target and db.accounts[accountName] then
		activeTargets[accountName] = nil
		ProbeAccount(accountName, db.accounts[accountName], false, target)
	end
end

function PermoksAccountManager:SendAccountUpdates(isLogin)
	local db = self.db.global
	if db.numAccounts == 1 then
		self:Print("Account Update failed: no synced accounts.")
		return
	end

	local onlineTargets = FindOnlineTargets()
	local now = GetServerTime()
	local message = { type = "updateaccount", account = db.accounts.main, login = isLogin and 1 }

	for accountName, accountInfo in pairs(db.accounts) do
		if accountName ~= "main" and now >= (db.accountRetryAfter[accountName] or 0) then
			local target = onlineTargets[accountName]
			if target then
				self:SendInfo("updateaccount", accountsPrefix, message, "WHISPER", target, isLogin, true)
			else
				ProbeAccount(accountName, accountInfo, isLogin)
			end
		end
	end
end

function PermoksAccountManager:UpdateCharacter(name, guid, key, info)
	local account = self.db.global.accounts[self.db.global.synchedCharacters[name]]
	if account and account.data[guid] then
		account.data[guid][key] = info
	end
end

function PermoksAccountManager:SendCharacterUpdate(key)
	local db = self.db.global
	local charInfo = self.charInfo
	if db.numAccounts == 1 or not charInfo then
		return
	end

	local now = GetServerTime()
	for accountName, retryAfter in pairs(db.accountRetryAfter) do
		if now >= retryAfter and db.accounts[accountName] then
			ProbeAccount(accountName, db.accounts[accountName])
		end
	end

	if not next(activeTargets) then
		return
	end

	local message = { type = "updatecharacter", guid = self:GetGUID(), key = key, info = charInfo[key] }
	for _, target in pairs(activeTargets) do
		self:SendInfo("updatecharacter:" .. key, accountsPrefix, message, "WHISPER", target)
	end
end

function PermoksAccountManager:UpdateAccounts()
	self.db.global.numAccounts = self:GetNumAccounts()

	if self.db.global.numAccounts > 1 then
		self:Print("Initiating Account Update.")
		C_Timer.After(15, function()
			PermoksAccountManager:SendAccountUpdates(true)
		end)
	end
end
