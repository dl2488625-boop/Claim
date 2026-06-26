local ReplicatedStorage = game:GetService("ReplicatedStorage")
local HttpService = game:GetService("HttpService")
local Players = game:GetService("Players")

local SCRIPT_VERSION = "mailbox-claim-all-local-2026-06-23-02"
local CLAIM_DELAY = 0.25
local EMPTY_RECHECK_DELAY = 0.9
local FAILURE_RETRY_DELAY = 2
local EMPTY_CONFIRMATIONS = 2

local LocalPlayer = Players.LocalPlayer
if not LocalPlayer then
	pcall(function()
		Players:GetPropertyChangedSignal("LocalPlayer"):Wait()
	end)
	LocalPlayer = Players.LocalPlayer
end

local function waitForChild(parent, childName, timeout)
	local child = parent and parent:FindFirstChild(childName)
	if child then
		return child
	end

	if parent then
		return parent:WaitForChild(childName, timeout or 10)
	end

	return nil
end

local function findDescendantByName(root, childName)
	if not root then
		return nil
	end

	local direct = root:FindFirstChild(childName)
	if direct then
		return direct
	end

	for _, child in ipairs(root:GetDescendants()) do
		if child.Name == childName then
			return child
		end
	end

	return nil
end

local function safeRequire(module)
	if not module or not module:IsA("ModuleScript") then
		return nil
	end

	local ok, result = pcall(require, module)
	if ok then
		return result
	end

	warn("[MailboxClaimAll] require failed:", module:GetFullName(), tostring(result))
	return nil
end

local function requireNetworking()
	local sharedModules = waitForChild(ReplicatedStorage, "SharedModules", 10)
	local networking = safeRequire(waitForChild(sharedModules, "Networking", 10))
	if networking then
		return networking
	end

	return safeRequire(findDescendantByName(ReplicatedStorage, "Networking"))
end

local function isRemoteLike(instance)
	return instance
		and (instance:IsA("RemoteEvent")
			or instance:IsA("RemoteFunction")
			or instance.ClassName == "UnreliableRemoteEvent")
end

local function findRemoteByNames(names)
	local wanted = {}
	for _, name in ipairs(names) do
		wanted[string.lower(name)] = true
	end

	for _, instance in ipairs(ReplicatedStorage:GetDescendants()) do
		if isRemoteLike(instance) and wanted[string.lower(instance.Name)] then
			return instance
		end
	end

	return nil
end

local function fireRemote(remote, ...)
	if not remote then
		return false, nil, "remote missing"
	end

	if typeof(remote) == "Instance" then
		if remote:IsA("RemoteFunction") then
			return pcall(function(...)
				return remote:InvokeServer(...)
			end, ...)
		end

		if remote:IsA("RemoteEvent") or remote.ClassName == "UnreliableRemoteEvent" then
			local ok, err = pcall(function(...)
				remote:FireServer(...)
			end, ...)
			return ok, ok, ok and "fired" or err
		end
	end

	if type(remote) == "table" and type(remote.Fire) == "function" then
		return pcall(function(...)
			return remote:Fire(...)
		end, ...)
	end

	if type(remote) == "table" and type(remote.InvokeServer) == "function" then
		return pcall(function(...)
			return remote:InvokeServer(...)
		end, ...)
	end

	if type(remote) == "table" and type(remote.FireServer) == "function" then
		return pcall(function(...)
			return remote:FireServer(...)
		end, ...)
	end

	return false, nil, "unsupported remote: " .. tostring(typeof(remote) == "Instance" and remote.ClassName or type(remote))
end

local Networking = requireNetworking()
local Mailbox = Networking and Networking.Mailbox

local OpenInboxRemote = (Mailbox and (Mailbox.OpenInbox or Mailbox.List))
	or findRemoteByNames({ "MailboxOpenInbox", "MailboxList", "OpenInbox", "List" })
local ClaimRemote = (Mailbox and Mailbox.Claim)
	or findRemoteByNames({ "MailboxClaim", "Claim" })

local function describeResult(result)
	if type(result) == "table" then
		local ok, encoded = pcall(function()
			return HttpService:JSONEncode(result)
		end)
		if ok then
			return encoded
		end
	end

	return tostring(result)
end

local function getInbox()
	local ok, inboxOrResult, message = fireRemote(OpenInboxRemote)
	if ok and type(inboxOrResult) == "table" then
		return inboxOrResult
	end

	if ok and inboxOrResult == true and type(message) == "table" then
		return message
	end

	warn("[MailboxClaimAll] inbox fetch failed:", tostring(inboxOrResult), tostring(message))
	return {}
end

local function getInboxTable(rawInbox)
	if type(rawInbox) ~= "table" then
		return {}
	end

	for _, fieldName in ipairs({ "Inbox", "Mails", "Mail", "Gifts", "Data", "Items" }) do
		local value = rawInbox[fieldName]
		if type(value) == "table" then
			return value
		end
	end

	return rawInbox
end

local function getMailItems(mail)
	if type(mail) ~= "table" then
		return nil
	end

	return mail.Items or mail.ItemsList or mail.Gifts or mail.Payload or mail.ItemList
end

local function summarizeItem(item)
	if type(item) ~= "table" then
		return tostring(item)
	end

	local category = item.Category or item.Type or item.ItemType or "Item"
	local name = item.ItemName or item.DisplayName or item.Name or item.ItemKey or item.Id or "?"
	local count = item.Count or item.Amount or item.Quantity or 1
	return ("%s:%s x%s"):format(tostring(category), tostring(name), tostring(count))
end

local function summarizeMail(mail)
	if type(mail) ~= "table" then
		return "unknown mail"
	end

	local from = mail.FromName or mail.SenderName or mail.From or mail.Sender or "?"
	local items = getMailItems(mail)
	local itemTexts = {}

	if type(items) == "table" then
		for _, item in pairs(items) do
			table.insert(itemTexts, summarizeItem(item))
		end
	end

	table.sort(itemTexts)

	if #itemTexts == 0 then
		return ("from=%s | %s"):format(tostring(from), describeResult(mail))
	end

	return ("from=%s | %s"):format(tostring(from), table.concat(itemTexts, ", "))
end

local function getMailId(key, mail)
	if type(mail) == "table" then
		for _, fieldName in ipairs({ "Id", "ID", "MailId", "MailID", "GiftId", "GiftID", "UUID", "Guid", "Key" }) do
			local value = mail[fieldName]
			if value ~= nil and tostring(value) ~= "" then
				return tostring(value)
			end
		end
	end

	if type(key) == "string" and key ~= "" then
		return key
	end

	return nil
end

local function getMailEntries(inbox)
	local entries = {}
	for key, mail in pairs(getInboxTable(inbox)) do
		local id = getMailId(key, mail)
		if id then
			table.insert(entries, {
				Id = id,
				Mail = mail
			})
		end
	end

	table.sort(entries, function(a, b)
		return a.Id < b.Id
	end)

	return entries
end

local function getWaitSeconds(message)
	local text = tostring(message or "")
	local seconds = text:match("[Ww]ait%s+(%d+)s")
		or text:match("[Ww]ait%s+(%d+)%s*seconds?")
		or text:match("(%d+)%s*seconds?")
	return tonumber(seconds)
end

print("[MailboxClaimAll] loaded", SCRIPT_VERSION)

if not LocalPlayer then
	warn("[MailboxClaimAll] LocalPlayer not found; run this as a LocalScript/client script")
	return
end

if not OpenInboxRemote then
	warn("[MailboxClaimAll] Mailbox OpenInbox/List remote not found")
	return
end

if not ClaimRemote then
	warn("[MailboxClaimAll] Mailbox Claim remote not found")
	return
end

local claimed = 0
local failed = 0
local emptyCount = 0
local loopCount = 0

while true do
	loopCount += 1
	local inbox = getInbox()
	local entries = getMailEntries(inbox)

	if #entries == 0 then
		emptyCount += 1
		print(("[MailboxClaimAll] inbox empty check %d/%d"):format(emptyCount, EMPTY_CONFIRMATIONS))

		if emptyCount >= EMPTY_CONFIRMATIONS then
			break
		end

		task.wait(EMPTY_RECHECK_DELAY)
		continue
	end

	emptyCount = 0
	print(("[MailboxClaimAll] loop %d | found %d mail(s)"):format(loopCount, #entries))

	local claimedThisLoop = 0
	local longestWait = 0

	for _, entry in ipairs(entries) do
		local ok, success, message = fireRemote(ClaimRemote, entry.Id)

		if ok and success then
			claimed += 1
			claimedThisLoop += 1
			print(("[MailboxClaimAll] claimed %s | %s"):format(entry.Id, summarizeMail(entry.Mail)))
		else
			failed += 1
			longestWait = math.max(longestWait, getWaitSeconds(message) or 0)
			warn(("[MailboxClaimAll] failed %s | ok=%s | success=%s | message=%s"):format(
				entry.Id,
				tostring(ok),
				tostring(success),
				tostring(message)
			))
		end

		task.wait(CLAIM_DELAY)
	end

	if claimedThisLoop == 0 then
		local retryDelay = math.max(longestWait + 0.35, FAILURE_RETRY_DELAY)
		warn(("[MailboxClaimAll] no mail claimed this loop; retrying in %.2fs"):format(retryDelay))
		task.wait(retryDelay)
	else
		task.wait(EMPTY_RECHECK_DELAY)
	end
end

local remaining = 0
for _, _ in ipairs(getMailEntries(getInbox())) do
	remaining += 1
end

print(("[MailboxClaimAll] done | claimed=%d | failed=%d | remaining=%d"):format(claimed, failed, remaining))