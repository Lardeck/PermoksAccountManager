local addonName, PermoksAccountManager = ...
PermoksAccountManager.modules = {}
local accountsPrefix = "PAM_ACCOUNTS"
local requestedAccepts = {}
local requestedSyncs = {}
local activeTargets = {}
local pendingUpdates = {}
local suppressNotFoundUntil = 0

local notFoundPattern = "^" .. ERR_CHAT_PLAYER_NOT_FOUND_S:gsub("([%(%)%.%%%+%-%*%?%[%]%^%$])", "%%%1"):gsub("%%%%s", ".+") .. "$"
ChatFrameUtil.AddMessageEventFilter("CHAT_MSG_SYSTEM", function(_, _, msg)
	if GetTime() < suppressNotFoundUntil and not issecretvalue(msg) and msg:match(notFoundPattern) then
		return true
	end
end)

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
	local found = {}
	local realm = GetNormalizedRealmName()
	local connectedRealms = not PermoksAccountManager.isForever and GetAutoCompleteRealms()
	local onlineGUIDs = GetOnlineGUIDs()

	for accountName, accountInfo in pairs(PermoksAccountManager.db.global.accounts) do
		if accountName ~= "main" then
			for altGUID, altData in pairs(accountInfo.data) do
				if PermoksAccountManager.isForever or altData.realm == realm or tContains(connectedRealms, altData.realm) then
					local characterName = GetCharacterName(altData, realm)
					local friendInfo = C_FriendList.GetFriendInfo(characterName)
					if onlineGUIDs[altGUID] or (friendInfo and friendInfo.connected) then
						found[accountName] = characterName
						activeTargets[accountName] = characterName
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
	if not deserializedMsg or not deserializedMsg.type then
		return
	end

	local msgType = deserializedMsg.type
	if msgType == "syncrequest" then
		if db.blockedCharacters[sender] then
			return
		end

		requestedAccepts[sender] = true
		self:Print(sender, "requests a sync. Type |cff00ff00/pam accept name|r to accept it or |cff00ff00/pam block name|r to block it. Don't forget the realm if it's in the name.")
	elseif msgType == "syncaccepted" then
		if requestedSyncs[sender] then
			self:Print(sender, "accepted the sync request.")
			self:Print("Don't forget to use the 'Send Update' button if you add/remove characters afterwards.")
			self:SyncCharacter(sender)
			activeTargets[db.synchedCharacters[sender]] = sender

			if deserializedMsg.account then
				self:AddAccount(deserializedMsg.account, sender)
				self:SendAccountUpdate(sender, true)
			end
		else
			self:Print(sender, "tried to sync with you.")
		end
	else
		local accountName = db.synchedCharacters[sender]
		if db.blockedCharacters[sender] or not accountName then
			return
		end
		activeTargets[accountName] = sender

		if msgType == "ping" then
			self:SendInfo("pong", accountsPrefix, { type = "pong" }, "WHISPER", sender, true)
		elseif msgType == "pong" then
			local pending = pendingUpdates[accountName]
			if pending then
				pendingUpdates[accountName] = nil
				local message = { type = "updateaccount", account = db.accounts.main, login = pending == 1 and 1 or nil }
				self:SendInfo("updateaccount", accountsPrefix, message, "WHISPER", sender, true, true)
			end
		elseif msgType == "updateaccount" then
			if deserializedMsg.account then
				self:AddAccount(deserializedMsg.account, sender)

				if deserializedMsg.login then
					self:SendAccountUpdate(sender)
				end
			end
		elseif msgType == "updatecharacter" then
			if deserializedMsg.guid and deserializedMsg.key and deserializedMsg.info then
				self:UpdateCharacter(sender, deserializedMsg.guid, deserializedMsg.key, deserializedMsg.info)
			end
		end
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
	activeTargets[self.db.global.synchedCharacters[name]] = name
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

	for characterName, oldAccountName in pairs(self.db.global.synchedCharacters) do
		if oldAccountName == accountName then
			self.db.global.synchedCharacters[characterName] = nil
		end
	end

	self.db.global.accounts[accountName] = nil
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

function PermoksAccountManager:SendAccountUpdates(isLogin)
	local db = self.db.global
	if db.numAccounts == 1 then
		self:Print("Account Update failed: no synced accounts.")
		return
	end

	local onlineTargets = FindOnlineTargets()
	local realm = GetNormalizedRealmName()
	local connectedRealms = not self.isForever and GetAutoCompleteRealms()
	local message = { type = "updateaccount", account = db.accounts.main, login = isLogin and 1 }
	local sentAny = false

	for accountName, accountInfo in pairs(db.accounts) do
		if accountName ~= "main" then
			local target = onlineTargets[accountName]
			if target then
				self:SendInfo("updateaccount", accountsPrefix, message, "WHISPER", target, isLogin or sentAny, true)
				sentAny = true
			else
				local candidates = {}
				for _, altData in pairs(accountInfo.data) do
					if self.isForever or altData.realm == realm or tContains(connectedRealms, altData.realm) then
						tinsert(candidates, GetCharacterName(altData, realm))
					end
				end

				if #candidates == 0 then
					self:Print("Account Update failed: no synced characters found for", accountName)
				else
					pendingUpdates[accountName] = isLogin and 1 or 0
					suppressNotFoundUntil = GetTime() + 3
					self:Print("Searching for online character on", accountName, "...")
					for _, characterName in ipairs(candidates) do
						self:SendInfo("ping", accountsPrefix, { type = "ping" }, "WHISPER", characterName, true)
					end
					C_Timer.After(3, function()
						if pendingUpdates[accountName] then
							pendingUpdates[accountName] = nil
							activeTargets[accountName] = nil
							PermoksAccountManager:Print("Account Update failed: no online character responded on", accountName)
						end
					end)
				end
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
	local charInfo = self.charInfo
	if self.db.global.numAccounts == 1 or not charInfo or not next(activeTargets) then
		return
	end

	local message = { type = "updatecharacter", guid = self:GetGUID(), key = key, info = charInfo[key] }
	for _, target in pairs(activeTargets) do
		self:SendInfo("updatecharacter", accountsPrefix, message, "WHISPER", target, true)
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
