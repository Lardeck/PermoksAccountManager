local addonName, PermoksAccountManager = ...
local AceComm = LibStub("AceComm-3.0")
local CTL = ChatThrottleLib

local MAX_CHUNK_PAYLOAD = 239 -- 255 minus max header "\0059999:9999:9999:" (16 bytes)
local SEND_COOLDOWN = 60

local lastTimeSend = {}
local registeredCallbacks = {}
local incomingBuffers = {}
local nextMessageID = random(0, 9999)
local suppressNotFound = {}

ChatFrameUtil.AddMessageEventFilter("CHAT_MSG_SYSTEM", function(_, _, msg)
	local whisper = not issecretvalue(msg) and suppressNotFound[msg]
	if not whisper then
		return
	end

	whisper.remaining = whisper.remaining - 1
	if whisper.remaining == 0 then
		suppressNotFound[msg] = nil
	end

	PermoksAccountManager:AccountTargetNotFound(whisper.target)
	return true
end)

local commFrame = CreateFrame("Frame")
commFrame:RegisterEvent("CHAT_MSG_ADDON")
commFrame:SetScript("OnEvent", function(_, _, prefix, message, distribution, sender)
	local callback = registeredCallbacks[prefix]
	if not callback or strbyte(message) ~= 5 then
		return
	end

	local msgID, index, total, payload = strsplit(":", message, 4)
	index, total = tonumber(index), tonumber(total)
	sender = Ambiguate(sender, "none")
	suppressNotFound[string.format(ERR_CHAT_PLAYER_NOT_FOUND_S, sender)] = nil

	if total == 1 then
		return callback(prefix, payload, distribution, sender)
	end

	local key = strjoin("\t", prefix, distribution, sender, msgID)
	local entry = incomingBuffers[key]
	if not entry then
		entry = { received = 0, chunks = {} }
		incomingBuffers[key] = entry
	end

	if not entry.chunks[index] then
		entry.chunks[index] = payload
		entry.received = entry.received + 1
	end

	if entry.received == total then
		incomingBuffers[key] = nil
		callback(prefix, table.concat(entry.chunks), distribution, sender)
	end
end)

function PermoksAccountManager:RegisterComm(prefix, callback)
	registeredCallbacks[prefix] = callback
	C_ChatInfo.RegisterAddonMessagePrefix(prefix)
end

function PermoksAccountManager:Deserialze(msg)
	return C_EncodingUtil.DeserializeCBOR(C_EncodingUtil.DecompressString(C_EncodingUtil.DecodeBase64(msg)))
end

function PermoksAccountManager:Serialize(msg)
	return C_EncodingUtil.EncodeBase64(C_EncodingUtil.CompressString(C_EncodingUtil.SerializeCBOR(msg, { ignoreSerializationErrors = true })))
end

function PermoksAccountManager:RequestData(prefix, channel, target)
	AceComm:SendCommMessage(prefix, "request", channel, target or nil)
end

local function SendChunkedMessage(prefix, text, channel, target, useCallback, isSynch)
	nextMessageID = (nextMessageID + 1) % 10000
	local msgID = nextMessageID
	local total = max(1, ceil(#text / MAX_CHUNK_PAYLOAD))
	local queueName = target and (prefix .. ":" .. target) or prefix
	local completed, failed, lastResult = 0, 0, nil

	if channel == "WHISPER" and target then
		suppressNotFound[string.format(ERR_CHAT_PLAYER_NOT_FOUND_S, target)] = { target = target, remaining = total }
	end

	local function onChunkSent(_, didSend, sendResult)
		completed = completed + 1
		if not didSend then
			failed, lastResult = failed + 1, sendResult
		end
		if completed < total then
			return
		end
		if failed > 0 then
			local errMsg = string.format("Failed to send data to %s (%d/%d chunks failed, error: %s).", target or channel, failed, total, tostring(lastResult))
			PermoksAccountManager[useCallback and "Print" or "Debug"](PermoksAccountManager, errMsg)
		elseif useCallback then
			if isSynch then
				PermoksAccountManager:Print(string.format("%s - data sent! This message has to appear on both accounts before you can reload or log out.", target))
			elseif target then
				PermoksAccountManager:Print(string.format("%s - data sent!", target))
			end
		end
	end

	for index = 1, total do
		local startPos = (index - 1) * MAX_CHUNK_PAYLOAD + 1
		local packet = string.format("\005%d:%d:%d:%s", msgID, index, total, strsub(text, startPos, startPos + MAX_CHUNK_PAYLOAD - 1))
		CTL:SendAddonMessage("NORMAL", prefix, packet, channel, target, queueName, onChunkSent, index)
	end
end

function PermoksAccountManager:SendInfo(type, prefix, msg, channel, target, overrideLimit, useCallback, isSynch)
	if not msg then
		return
	end

	target = target and Ambiguate(target, "none")
	local cooldownKey = target and (type .. ":" .. target) or type
	local elapsed = GetTime() - (lastTimeSend[cooldownKey] or 0)
	if not overrideLimit and elapsed < SEND_COOLDOWN then
		if useCallback then
			self:Print(string.format("Failed to send data: please wait %d seconds before sending again.", ceil(SEND_COOLDOWN - elapsed)))
		end
		return
	end

	local ok, encoded = pcall(self.Serialize, self, msg)
	if not ok or not encoded then
		local errMsg = string.format("Failed to send data: serialization failed (%s).", tostring(encoded))
		self[useCallback and "Print" or "Debug"](self, errMsg)
		return
	end

	if useCallback then
		self:Print(string.format("Try sending data to %s ...", target or channel))
	end

	if registeredCallbacks[prefix] then
		SendChunkedMessage(prefix, encoded, channel, target or nil, useCallback, isSynch)
	else
		if channel == "WHISPER" and target then
			suppressNotFound[string.format(ERR_CHAT_PLAYER_NOT_FOUND_S, target)] = { target = target, remaining = 1 }
		end
		AceComm:SendCommMessage(prefix, encoded, channel, target or nil)
	end

	lastTimeSend[cooldownKey] = GetTime()
	return true
end
