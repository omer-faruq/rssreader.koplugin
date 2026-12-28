local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Dispatcher = require("dispatcher")
local UIManager = require("ui/uimanager")
local NetworkMgr = require("ui/network/manager")
local Menu = require("ui/widget/menu")
local InfoMessage = require("ui/widget/infomessage")
local Button = require("ui/widget/button")
local Blitbuffer = require("ffi/blitbuffer")
local HorizontalSpan = require("ui/widget/horizontalspan")
local Device = require("device")
local _ = require("gettext")
local json = require("common/json")
local util = require("util")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local DataStorage = require("datastorage")

local Screen = Device.screen
local Input = Device.input

local Accounts = require("rssreader_accounts")
local MenuBuilder = require("rssreader_menu")
local backends = require("rssreader_menu_backends")
local utils = require("rssreader_menu_utils")

-- Optional: adds the ways back to the feed list from an article opened as a
-- document. Loaded defensively so a problem in there can never keep the plugin
-- itself from starting.
local ReaderReturn
do
    local ok, module_or_err = pcall(require, "rssreader_reader_return")
    if ok then
        ReaderReturn = module_or_err
    else
        logger.warn("RSSReader: reader-return helpers unavailable:", module_or_err)
    end
end

local FEED_STATE_MAX_AGE_SECONDS = 30 * 60

local RSSReader = WidgetContainer:extend{
    name = "rssreader",
    is_doc_only = false,
}

function RSSReader:init()
    self.accounts = Accounts:new()
    self.history = {}
    self.current_menu_info = nil
    self.closing_for_navigation = false
    self.feed_states = {}
    self.last_feed_key = nil
    self.root_reopen = nil
    self._preserve_feed_state = false
    self.state_file = DataStorage:getSettingsDir() .. "/rssreader_state.json"
    self:installHistoryExclusion()
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    self:addLinkDialogButtons()
end

-- Optionally keep RSS article files out of KOReader's reading history ("Recent").
-- This only affects files opened from this plugin's cache/offline directories.
function RSSReader:installHistoryExclusion()
    local config = self.accounts and self.accounts.config
    if not config or not config.features or config.features.exclude_rss_articles_from_history ~= true then
        return
    end
    local ok, ReadHistory = pcall(require, "readhistory")
    if not ok or not ReadHistory or ReadHistory._rssreader_history_hooked then
        return
    end

    local data_dir = (DataStorage:getDataDir() or ""):gsub("\\", "/")
    if data_dir == "" then
        return
    end
    local cache_dir = data_dir .. "/cache/rssreader/"
    local offline_dir = data_dir .. "/rssreader_offline/"

    local function is_rss_path(file)
        if type(file) ~= "string" or file == "" then
            return false
        end
        local normalized = file:gsub("\\", "/")
        return normalized:find(cache_dir, 1, true) == 1
            or normalized:find(offline_dir, 1, true) == 1
    end

    local orig_addItem = ReadHistory.addItem
    local orig_updateLastBookTime = ReadHistory.updateLastBookTime
    local suppressed_file

    function ReadHistory:addItem(file, ts, no_flush)
        if is_rss_path(file) then
            suppressed_file = file
            return
        end
        suppressed_file = nil
        if orig_addItem then
            return orig_addItem(self, file, ts, no_flush)
        end
    end

    function ReadHistory:updateLastBookTime(no_flush)
        if suppressed_file then
            local top = self.hist and self.hist[1]
            if not top or top.file ~= suppressed_file then
                suppressed_file = nil
                return
            end
        end
        suppressed_file = nil
        if orig_updateLastBookTime then
            return orig_updateLastBookTime(self, no_flush)
        end
    end

    ReadHistory._rssreader_history_hooked = true
end

function RSSReader:getStateFilePath()
    return self.state_file
end

function RSSReader:getFeedKey(account_name, feed_id)
    if not account_name or feed_id == nil then
        return nil
    end
    return tostring(account_name) .. "::" .. tostring(feed_id)
end

function RSSReader:updateFeedState(account_name, feed_id, fields)
    if type(fields) ~= "table" then
        return
    end
    local key = self:getFeedKey(account_name, feed_id)
    if not key then
        return
    end
    local target = self.feed_states[key]
    if not target then
        target = {}
        self.feed_states[key] = target
    end
    for k, v in pairs(fields) do
        if type(v) == "table" then
            target[k] = util.tableDeepCopy(v)
        else
            target[k] = v
        end
    end
end

function RSSReader:getFeedState(account_name, feed_id)
    local key = self:getFeedKey(account_name, feed_id)
    if not key then
        return nil
    end
    return self.feed_states[key]
end

function RSSReader:clearFeedState(account_name, feed_id)
    local key = self:getFeedKey(account_name, feed_id)
    if not key then
        return
    end
    self.feed_states[key] = nil
end

function RSSReader:resetFeedNodeCache(feed_node)
    if not feed_node then
        return
    end
    feed_node._rss_stories = nil
    feed_node._rss_story_keys = nil
    feed_node._rss_page = nil
    feed_node._rss_has_more = nil
    feed_node._rss_menu_page = nil
end

function RSSReader:requestFeedStatePreservation()
    self._preserve_feed_state = true
end

function RSSReader:handleFeedMenuExit(menu_instance)
    if not menu_instance then
        self._preserve_feed_state = false
        return
    end
    local feed_node = menu_instance._rss_feed_node
    if not feed_node then
        self._preserve_feed_state = false
        return
    end
    local account_name = feed_node._account_name or "unknown"
    if self._preserve_feed_state then
        self._preserve_feed_state = false
        return
    end
    self:clearFeedState(account_name, feed_node.id)
    self:resetFeedNodeCache(feed_node)
    local key = self:getFeedKey(account_name, feed_node.id)
    if self.last_feed_key == key then
        self.last_feed_key = nil
    end
    self._preserve_feed_state = false
end

function RSSReader:saveNavigationState()
    local state = {
        timestamp = os.date("!%Y-%m-%dT%H:%M:%SZ"),
        menu_stack = {},
        current_feed_state = nil,
    }
    local now = os.time()

    -- Build menu stack from history
    for i, reopen_func in ipairs(self.history) do
        table.insert(state.menu_stack, {
            index = i,
            type = "history_entry"
        })
    end

    -- Add current menu if exists
    if self.current_menu_info then
        table.insert(state.menu_stack, {
            index = #self.history + 1,
            type = "current_menu"
        })
    end

    -- Capture feed state if current menu has feed node
    local current_menu = self.current_menu_info and self.current_menu_info.menu
    local feed_node = current_menu and current_menu._rss_feed_node
    if not feed_node and self.last_feed_key then
        feed_node = self.feed_states[self.last_feed_key]
    end
    if current_menu and current_menu._rss_feed_node then
        feed_node = current_menu._rss_feed_node
    end
    if feed_node and feed_node.id then
        local menu_page
        if current_menu and type(current_menu.page) == "number" then
            menu_page = current_menu.page
        elseif type(feed_node._rss_menu_page) == "number" then
            menu_page = feed_node._rss_menu_page
        end
        if menu_page then
            local account_name = feed_node._account_name or "unknown"
            local current_page = feed_node._rss_page or 0
            local has_more = feed_node._rss_has_more or false
            local stories_copy = feed_node._rss_stories and util.tableDeepCopy(feed_node._rss_stories) or {}
            local story_keys_copy = {}
            for key, value in pairs(feed_node._rss_story_keys or {}) do
                story_keys_copy[key] = value and true or nil
            end

            self:updateFeedState(account_name, feed_node.id, {
                menu_page = menu_page,
                stories = stories_copy,
                story_keys = story_keys_copy,
                current_page = current_page,
                has_more = has_more,
                feed_url = feed_node.url,
                feed_title = feed_node.title,
            })

            state.current_feed_state = {
                account_name = account_name,
                feed_id = feed_node.id,
                feed_title = feed_node.title,
                feed_url = feed_node.url,
                stories = stories_copy,
                story_keys = story_keys_copy,
                current_page = current_page,
                next_fetch_index = current_page + 1,
                has_more = has_more,
                menu_page = menu_page,
            }
            state.current_feed_state_timestamp = now
        end
    end

    -- Save to file
    local file = io.open(self.state_file, "w")
    if file then
        file:write(json.encode(state))
        file:close()
    end
end

function RSSReader:loadNavigationState()
    local file = io.open(self.state_file, "r")
    if not file then
        return nil
    end

    local content = file:read("*all")
    file:close()

    if content and content ~= "" then
        local ok, state = pcall(function() return json.decode(content) end)
        if ok and state then
            return state
        end
    end

    return nil
end

function RSSReader:isFeedStateRecent(state, current_time)
    if not state or not state.current_feed_state then
        return false
    end
    local last_timestamp = state.current_feed_state_timestamp
    if type(last_timestamp) == "string" then
        last_timestamp = tonumber(last_timestamp)
    end
    if type(last_timestamp) ~= "number" then
        return false
    end
    local now = current_time or os.time()
    return (now - last_timestamp) <= FEED_STATE_MAX_AGE_SECONDS
end

function RSSReader:restoreNavigationState(state)
    if not state or not state.current_feed_state then
        return false
    end

    -- Try to restore feed list state
    local feed_state = state.current_feed_state
    
    -- Check if this is a pool restore
    if feed_state.account_name == "pool" then
        local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
        builder:showPoolStoryList()
        return true
    end

    local OfflineMenu = require("rssreader_offline_menu")
    if feed_state.account_name == OfflineMenu.ACCOUNT_NAME then
        local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
        return OfflineMenu.restore(builder, feed_state)
    end

    local accounts = self.accounts:getAccounts()

    -- Find matching account
    local target_account = nil
    for _, account in ipairs(accounts) do
        if account.name == feed_state.account_name then
            target_account = account
            break
        end
    end

    if not target_account then
        return false
    end

    -- Restore feed list
    self:restoreFeedState(target_account, feed_state)
    return true
end

-- A feed list rebuilt on the way back from an article has nothing above it,
-- so Back would skip its folders and land on the account list. Put the way up
-- in the history instead: the account list, then a step that opens the
-- account's tree and the folders down to this feed. That step fetches the
-- tree only if Back is actually pressed, so the return itself stays instant.
function RSSReader:pushTreeReturnPath(builder, account, client, feed_id, show_node)
    if #self.history > 0 or not self.root_reopen or feed_id == nil then
        return
    end
    local root_reopen = self.root_reopen
    table.insert(self.history, root_reopen)
    table.insert(self.history, function()
        NetworkMgr:runWhenOnline(function()
            local ok, tree = client:buildTree()
            if not ok or type(tree) ~= "table" then
                -- Nothing is on screen at this point; the account list is
                -- the next best place.
                root_reopen()
                return
            end
            show_node(builder, account, client, tree)
            local path = utils.findTreePath(tree, { kind = "feed", id = tostring(feed_id) }) or {}
            for i = 1, #path - 1 do
                if path[i].kind == "folder" then
                    show_node(builder, account, client, path[i])
                end
            end
        end)
    end)
end

function RSSReader:restoreFeedState(account, feed_state)
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }

    if account.type == "newsblur" then
        self:restoreNewsBlurFeed(builder, account, feed_state)
    elseif account.type == "commafeed" then
        self:restoreCommaFeedFeed(builder, account, feed_state)
    elseif account.type == "freshrss" then
        self:restoreFreshRSSFeed(builder, account, feed_state)
    elseif account.type == "fever" then
        self:restoreFeverFeed(builder, account, feed_state)
    elseif account.type == "miniflux" then
        self:restoreMinifluxFeed(builder, account, feed_state)
    elseif account.type == "feedbin" then
        self:restoreFeedbinFeed(builder, account, feed_state)
    elseif account.type == "local" then
        self:restoreLocalFeed(builder, account, feed_state)
    end
end

function RSSReader:restoreFreshRSSFeed(builder, account, feed_state)  
    if not self.accounts or type(self.accounts.getFreshRSSClient) ~= "function" then  
        return  
    end  
  
    local client, err = self.accounts:getFreshRSSClient(account)  
    if not client then  
        return  
    end  
  
    -- Create a mock feed node with restored state  
    local feed_node = {  
        kind = "feed",  
        id = feed_state.feed_id,  
        title = feed_state.feed_title,  
        api_feed_id = "user/-/state/com.google/reading-list",  
        is_special_feed = true,  
        _account_name = feed_state.account_name,  
        _rss_stories = feed_state.stories,  
        _rss_story_keys = {},  
        _rss_page = feed_state.current_page,  
        _rss_has_more = feed_state.has_more,  
        _rss_menu_page = feed_state.menu_page,  
        feed = { unreadCount = 0 }  
    }  
  
    -- Rebuild story keys  
    for _, story in ipairs(feed_state.stories or {}) do  
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id  
        if key then  
            feed_node._rss_story_keys[key] = true  
        end  
    end  
  
    -- Show the restored feed  
    self:pushTreeReturnPath(builder, account, client, feed_node.id, backends.showFreshRSSNode)
    backends.showFreshRSSFeed(builder, account, client, feed_node, { reuse = true, menu_page = feed_state.menu_page })  
end

function RSSReader:restoreFeverFeed(builder, account, feed_state)
    if not self.accounts or type(self.accounts.getFeverClient) ~= "function" then
        return
    end

    local client, err = self.accounts:getFeverClient(account)
    if not client then
        return
    end

    local feed_node = {
        kind = "feed",
        id = feed_state.feed_id,
        title = feed_state.feed_title,
        _account_name = feed_state.account_name,
        _rss_stories = feed_state.stories,
        _rss_story_keys = {},
        _rss_page = feed_state.current_page,
        _rss_has_more = feed_state.has_more,
        _rss_menu_page = feed_state.menu_page,
        feed = { unreadCount = 0 }
    }

    for _, story in ipairs(feed_state.stories or {}) do
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id
        if key then
            feed_node._rss_story_keys[key] = true
        end
    end

    backends.showFeverFeed(builder, account, client, feed_node, { reuse = true, menu_page = feed_state.menu_page })
end

function RSSReader:restoreMinifluxFeed(builder, account, feed_state)  
    if not self.accounts or type(self.accounts.getMinifluxClient) ~= "function" then  
        return  
    end  
  
    local client, err = self.accounts:getMinifluxClient(account)  
    if not client then  
        return  
    end  
  
    -- Create a mock feed node with restored state  
    local feed_node = {  
        kind = "feed",  
        id = feed_state.feed_id,  
        title = feed_state.feed_title,  
        _account_name = feed_state.account_name,  
        _rss_stories = feed_state.stories,  
        _rss_story_keys = {},  
        _rss_page = feed_state.current_page,  
        _rss_has_more = feed_state.has_more,  
        _rss_menu_page = feed_state.menu_page,  
        feed = { unreadCount = 0 }  
    }  
  
    -- Rebuild story keys  
    for _, story in ipairs(feed_state.stories or {}) do  
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id  
        if key then  
            feed_node._rss_story_keys[key] = true  
        end  
    end  
  
    -- Show the restored feed  
    self:pushTreeReturnPath(builder, account, client, feed_node.id, backends.showMinifluxNode)
    backends.showMinifluxFeed(builder, account, client, feed_node, { reuse = true, menu_page = feed_state.menu_page })  
end

function RSSReader:restoreFeedbinFeed(builder, account, feed_state)
    if not self.accounts or type(self.accounts.getFeedbinClient) ~= "function" then
        return
    end

    local client, err = self.accounts:getFeedbinClient(account)
    if not client then
        return
    end

    -- Create a mock feed node with restored state
    local feed_node = {
        kind = "feed",
        id = feed_state.feed_id,
        title = feed_state.feed_title,
        _account_name = feed_state.account_name,
        _rss_stories = feed_state.stories,
        _rss_story_keys = {},
        _rss_page = feed_state.current_page,
        _rss_has_more = feed_state.has_more,
        _rss_menu_page = feed_state.menu_page,
        feed = { unreadCount = 0 }
    }

    -- Rebuild story keys
    for _, story in ipairs(feed_state.stories or {}) do
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id
        if key then
            feed_node._rss_story_keys[key] = true
        end
    end

    -- Show the restored feed
    self:pushTreeReturnPath(builder, account, client, feed_node.id, backends.showFeedbinNode)
    backends.showFeedbinFeed(builder, account, client, feed_node, { reuse = true, menu_page = feed_state.menu_page })
end

function RSSReader:restoreLocalFeed(builder, account, feed_state)
    if not builder or not account or not feed_state then
        return
    end

    local account_name = account.name or "local"
    local feed
    if builder.local_store and account_name then
        local feeds = builder.local_store:listFeeds(account_name)
        for _, candidate in ipairs(feeds) do
            if (feed_state.feed_url and candidate.url == feed_state.feed_url)
                or (candidate.id and feed_state.feed_id and candidate.id == feed_state.feed_id) then
                feed = util.tableDeepCopy(candidate)
                break
            end
        end
    end

    if not feed then
        feed = {
            id = feed_state.feed_id,
            title = feed_state.feed_title,
            url = feed_state.feed_url,
        }
    end

    feed.id = feed.id or feed_state.feed_id or feed.url or feed.title
    feed.title = feed.title or feed_state.feed_title
    feed.url = feed.url or feed_state.feed_url

    local feed_node = {
        id = feed.id,
        title = feed.title,
        _account_name = account_name,
        _rss_reader = self,
        _rss_stories = util.tableDeepCopy(feed_state.stories or {}),
        _rss_story_keys = {},
        _rss_page = feed_state.current_page or 1,
        _rss_has_more = feed_state.has_more or false,
        _rss_menu_page = feed_state.menu_page,
    }

    for _, story in ipairs(feed_node._rss_stories) do
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id
        if key then
            feed_node._rss_story_keys[key] = true
        end
    end

    self:updateFeedState(account_name, feed_node.id, {
        menu_page = feed_node._rss_menu_page,
        stories = feed_node._rss_stories,
        story_keys = feed_node._rss_story_keys,
        current_page = feed_node._rss_page,
        has_more = feed_node._rss_has_more,
        feed_url = feed.url,
        feed_title = feed.title,
    })

    feed._rss_feed_node = feed_node
    feed._rss_account_name = account_name

    builder:showLocalFeed(feed, {
        account_name = account_name,
        reuse = true,
    })
end

function RSSReader:restoreNewsBlurFeed(builder, account, feed_state)
    if not self.accounts or type(self.accounts.getNewsBlurClient) ~= "function" then
        return
    end

    local client, err = self.accounts:getNewsBlurClient(account)
    if not client then
        return
    end

    -- Create a mock feed node with restored state
    local feed_node = {
        id = feed_state.feed_id,
        title = feed_state.feed_title,
        account_name = feed_state.account_name,
        _rss_stories = feed_state.stories,
        _rss_story_keys = {},
        _rss_page = feed_state.current_page,
        _rss_has_more = feed_state.has_more,
        _rss_menu_page = feed_state.menu_page,
    }
    self:updateFeedState(feed_state.account_name, feed_state.feed_id, {
        menu_page = feed_state.menu_page,
    })

    -- Rebuild story keys
    for _, story in ipairs(feed_state.stories) do
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id
        if key then
            feed_node._rss_story_keys[key] = true
        end
    end

    -- Show the restored feed
    self:pushTreeReturnPath(builder, account, client, feed_node.id, backends.showNewsBlurNode)
    backends.showNewsBlurFeed(builder, account, client, feed_node, { reuse = true, menu_page = feed_state.menu_page })
end

function RSSReader:restoreCommaFeedFeed(builder, account, feed_state)
    if not self.accounts or type(self.accounts.getCommaFeedClient) ~= "function" then
        return
    end

    local client, err = self.accounts:getCommaFeedClient(account)
    if not client then
        return
    end

    -- Create a mock feed node with restored state
    local feed_node = {
        id = feed_state.feed_id,
        title = feed_state.feed_title,
        account_name = feed_state.account_name,
        _rss_stories = feed_state.stories,
        _rss_story_keys = {},
        _rss_page = feed_state.current_page,
        _rss_has_more = feed_state.has_more
    }

    -- Rebuild story keys
    for _, story in ipairs(feed_state.stories) do
        local key = story.story_hash or story.hash or story.guid or story.story_id or story.id
        if key then
            feed_node._rss_story_keys[key] = true
        end
    end

    -- Show the restored feed
    self:pushTreeReturnPath(builder, account, client, feed_node.id, backends.showCommaFeedNode)
    backends.showCommaFeedFeed(builder, account, client, feed_node, { reuse = true, menu_page = feed_state.menu_page })
end

function RSSReader:getTapAction()
    return G_reader_settings:readSetting("rssreader_tap_action", "preview")
end

function RSSReader:setTapAction(action)
    G_reader_settings:saveSetting("rssreader_tap_action", action)
end

function RSSReader:getListViewMode()
    return G_reader_settings:readSetting("rssreader_list_view_mode", "compact")
end

function RSSReader:setListViewMode(mode)
    G_reader_settings:saveSetting("rssreader_list_view_mode", mode)
end

function RSSReader:onDispatcherRegisterActions()
    Dispatcher:registerAction("rssreader_open", {
        category = "none",
        event = "RSSReader",
        title = _("RSS Reader"),
        general = true,
    })
    Dispatcher:registerAction("rssreader_offline_open", {
        category = "none",
        event = "RSSReaderOffline",
        title = _("RSS Reader: offline list"),
        general = true,
    })
    -- For a gesture or a Profile like "Wi-Fi on → download → Wi-Fi off":
    -- runs without the dialog, with the values it was last started with.
    Dispatcher:registerAction("rssreader_offline_download", {
        category = "none",
        event = "RSSReaderOfflineDownload",
        title = _("RSS Reader: download selected feeds"),
        general = true,
    })
    Dispatcher:registerAction("rssreader_offline_sync", {
        category = "none",
        event = "RSSReaderOfflineSync",
        title = _("RSS Reader: sync offline read states"),
        general = true,
    })
end

function RSSReader:onRSSReaderOffline()
    self:openAccountList({ skip_restore = true })
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
    require("rssreader_offline_menu").show(builder)
end

function RSSReader:onRSSReaderOfflineDownload()
    local OfflineStore = require("rssreader_offline_store")
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
    require("rssreader_offline_download").run(builder, OfflineStore.getSelection(), OfflineStore.getLastRun())
end

function RSSReader:onRSSReaderOfflineSync()
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
    require("rssreader_offline_sync").run(builder)
end

-- Offline Mode, automatic read-state sync: whatever was read offline goes
-- to the server as soon as the device is back online. Deferred a little so
-- whatever asked for the connection gets to use it first.
function RSSReader:onNetworkConnected()
    local OfflineSync = require("rssreader_offline_sync")
    if not OfflineSync.isAuto() or OfflineSync.pendingCount() == 0 then
        return
    end
    UIManager:scheduleIn(2, function()
        local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
        OfflineSync.autoSync(builder)
    end)
end

function RSSReader:addToMainMenu(menu_items)
    menu_items.rss_reader = {
        text = _("RSS Reader"),
        sorting_hint = "search",
        callback = function()
            self:openAccountList()
        end,
    }
end

function RSSReader:onRSSReader()
    self:openAccountList()
end

-- Only ever fires on the ReaderUI-side instance of the plugin; ReaderReturn
-- decides for itself whether this particular document came from a feed list.
function RSSReader:onReaderReady()
    if not ReaderReturn then
        return
    end
    local ok, err = pcall(ReaderReturn.setup, self)
    if not ok then
        logger.warn("RSSReader: reader-return setup failed:", err)
    end
end

-- The floating button lays itself out against the current screen size on every
-- paint, its tap zone does not: realign them after a rotation. Deliberately
-- returns nothing, so the event keeps propagating to ReaderUI, whose own
-- handler rescales the touch zones first -- hence the nextTick.
function RSSReader:onScreenResize()
    if not ReaderReturn or not self._rss_return_active then
        return
    end
    UIManager:nextTick(function()
        pcall(ReaderReturn.refreshTouchZone, self)
    end)
end

local function removeWidgetFromGroup(group, widget)
    if not group or not widget then
        return
    end
    for index = #group, 1, -1 do
        if group[index] == widget then
            table.remove(group, index)
            break
        end
    end
end

-- The Back button lives in the menu's page_info group, which Menu never puts in
-- its FocusManager layout. Append it as a last row so key-navigated devices can
-- reach it, and reinstall it after every updateItems (which rebuilds the layout).
local function appendBackButtonToLayout(menu_instance)
    local button = menu_instance._rss_back_button
    if not button or not menu_instance.layout then
        return
    end
    local last_row = menu_instance.layout[#menu_instance.layout]
    if last_row and last_row[1] == button then
        return
    end
    table.insert(menu_instance.layout, { button })
end

local function hookBackButtonIntoLayout(menu_instance)
    if not Device:hasDPad() or menu_instance._rss_layout_hooked then
        return
    end
    menu_instance._rss_layout_hooked = true
    local base_update_items = menu_instance.updateItems
    menu_instance.updateItems = function(this, ...)
        local ret = base_update_items(this, ...)
        appendBackButtonToLayout(this)
        return ret
    end
    appendBackButtonToLayout(menu_instance)
end

-- Menu binds the hardware Back key to Close, which tears down the whole
-- navigation stack instead of stepping up one level. Reroute it to whatever the
-- on-screen Back button currently does.
function RSSReader:bindBackKey(menu_instance)
    if not Device:hasKeys() or menu_instance._rss_back_key_bound or not menu_instance.key_events then
        return
    end
    menu_instance.key_events.Close = nil
    menu_instance.key_events.RssBack = Device:hasFewKeys()
        and { { "Left" } }
        or { { Input.group.Back } }
    menu_instance.onRssBack = function(this)
        local button = this._rss_back_button
        if button and button.callback then
            button.callback()
        else
            self:goBackFromMenu(this)
        end
        return true
    end
    menu_instance._rss_back_key_bound = true
end

function RSSReader:updateBackButton(menu_instance)
    if not menu_instance or not menu_instance.page_info then
        return
    end

    if #self.history == 0 then
        if not menu_instance._rss_back_span then
            menu_instance._rss_back_span = HorizontalSpan:new{ width = Screen:scaleBySize(16) }
        end
        if not menu_instance._rss_back_button then
            menu_instance._rss_back_button = Button:new{
                text = _("Back"),
                background = Blitbuffer.COLOR_WHITE,
                bordersize = 0,
                show_parent = menu_instance.show_parent or menu_instance,
            }
        elseif menu_instance._rss_back_button.setText then
            menu_instance._rss_back_button:setText(_("Back"), menu_instance._rss_back_button.width)
        else
            menu_instance._rss_back_button.text = _("Back")
        end
        menu_instance._rss_back_button.callback = function()
            self:goBack()
        end
        menu_instance._rss_back_button:enable()
        if not menu_instance._rss_back_inserted then
            table.insert(menu_instance.page_info, menu_instance._rss_back_span)
            table.insert(menu_instance.page_info, menu_instance._rss_back_button)
            menu_instance._rss_back_inserted = true
            menu_instance.page_info:resetLayout()
        end
        self:bindBackKey(menu_instance)
        hookBackButtonIntoLayout(menu_instance)
        return
    end

    if not menu_instance._rss_back_span then
        menu_instance._rss_back_span = HorizontalSpan:new{
            width = Screen:scaleBySize(16),
        }
    end
    if not menu_instance._rss_back_button then
        menu_instance._rss_back_button = Button:new{
            text = _("Back"),
            background = Blitbuffer.COLOR_WHITE,
            bordersize = 0,
            show_parent = menu_instance.show_parent or menu_instance,
        }
    elseif menu_instance._rss_back_button.setText then
        menu_instance._rss_back_button:setText(_("Back"), menu_instance._rss_back_button.width)
    else
        menu_instance._rss_back_button.text = _("Back")
    end

    menu_instance._rss_back_button.callback = function()
        self:goBackFromMenu(menu_instance)
    end
    menu_instance._rss_back_button:enable()

    if not menu_instance._rss_back_inserted then
        table.insert(menu_instance.page_info, menu_instance._rss_back_span)
        table.insert(menu_instance.page_info, menu_instance._rss_back_button)
        menu_instance._rss_back_inserted = true
    end
    menu_instance.page_info:resetLayout()
    self:bindBackKey(menu_instance)
    hookBackButtonIntoLayout(menu_instance)
end

-- "Next" at the end of an article opened as a document. The list it came from
-- is gone by now (and so is the plugin instance that showed it), so restore it
-- exactly like "Back to RSS list" does, find the article in it, and open the
-- next story the way the list would -- which also closes the restored list
-- again, before anything is repainted.
function RSSReader:openAdjacentArticle(only_unread)
    local utils = require("rssreader_menu_utils")
    local story_key = ReaderReturn and ReaderReturn.getArticleStoryKey()
    self:openAccountList({ force_restore = true })

    local menu = self.current_menu_info and self.current_menu_info.menu
    local context = menu and menu._rss_story_context
    local builder = menu and menu._rss_builder
    local stories = context and context.feed_node and context.feed_node._rss_stories
    local index
    for i, story in ipairs(stories or {}) do
        -- Offline stories carry the key their article was marked with.
        if story_key and (story._rss_offline_key or utils.storyUniqueKey(story)) == story_key then
            index = i
            break
        end
    end
    if not index or not builder then
        -- The restored list stays up, which is the next best thing.
        UIManager:show(InfoMessage:new{
            text = _("Could not find this article in its list."),
            timeout = 3,
        })
        return
    end

    local next_index = utils.findNextIndex(stories, index, function(story)
        return not only_unread or utils.isUnread(story)
    end)
    if not next_index or next_index == index then
        UIManager:show(InfoMessage:new{
            text = only_unread and _("No unread stories found.") or _("No more stories."),
            timeout = 3,
        })
        return
    end
    if context.open_story then
        context.open_story(next_index)
    else
        builder:openStoryDocument(stories, next_index, context)
    end
end

-- Leaving the list at root level while it sits on top of an article opened
-- from it: close that article too, see ReaderReturn.closeArticle.
function RSSReader:leaveArticleUnderneath()
    if ReaderReturn and self._rss_return_active then
        pcall(ReaderReturn.closeArticle, self)
    end
end

function RSSReader:goBackFromMenu(menu_instance)
    if menu_instance and menu_instance._rss_is_root_menu then
        if self.current_menu_info and self.current_menu_info.menu == menu_instance then
            self.current_menu_info = nil
        end
        self.history = {}
        UIManager:close(menu_instance)
        self:leaveArticleUnderneath()
        return
    end

    self:goBack()
end

function RSSReader:onMenuClosed(menu_instance)
    if UIManager:isWidgetShown(menu_instance) then
        return
    end

    if self.current_menu_info and self.current_menu_info.menu == menu_instance then
        self.current_menu_info = nil
        -- Only reset history if we're closing the top-level menu without navigating.
        if not self.closing_for_navigation and menu_instance._rss_is_root_menu then
            self.history = {}
        end
    end
    -- The user's Close (X) leaves the RSS list at whatever level it was, not
    -- just at root. But Menu also calls close_callback after every item tap,
    -- once the item's callback has run: by then that callback may already
    -- have shown the next menu in this one's place (tapping an account opens
    -- its tree), and the list is still up -- leaving the article then closed
    -- it from under the list.
    local list_still_up = self.current_menu_info and self.current_menu_info.menu
        and UIManager:isWidgetShown(self.current_menu_info.menu)
    if not self.closing_for_navigation and not list_still_up then
        self:leaveArticleUnderneath()
    end
end

function RSSReader:showMenu(menu_instance, reopen_func, opts)
    opts = opts or {}

    if #self.history == 0 and not opts.reset_history and not self.current_menu_info and self.root_reopen then
        table.insert(self.history, self.root_reopen)
    end

    -- opts.replace: the menu a refresh was started from. Take its place without
    -- touching history -- but only if it is still the current one, the fetch
    -- may have waited for Wi-Fi while the user moved on.
    local replaced = opts.replace and self.current_menu_info
        and self.current_menu_info.menu == opts.replace and opts.replace
    if replaced then
        menu_instance._rss_is_root_menu = replaced._rss_is_root_menu or false
    elseif opts.reset_history then
        self.history = {}
        menu_instance._rss_is_root_menu = true
    elseif self.current_menu_info and self.current_menu_info.reopen then
        table.insert(self.history, self.current_menu_info.reopen)
        menu_instance._rss_is_root_menu = false
    else
        menu_instance._rss_is_root_menu = menu_instance._rss_is_root_menu or false
    end

    if self.current_menu_info and self.current_menu_info.menu then
        self.closing_for_navigation = true
        UIManager:close(self.current_menu_info.menu)
        self.closing_for_navigation = false
    end

    menu_instance.close_callback = function()
        self:onMenuClosed(menu_instance)
    end

    self.current_menu_info = {
        menu = menu_instance,
        reopen = reopen_func,
    }
    menu_instance._rss_reader = self
    if menu_instance._rss_feed_node then
        self.last_feed_key = self:getFeedKey(menu_instance._rss_feed_node._account_name or "unknown", menu_instance._rss_feed_node.id)
    end

    UIManager:show(menu_instance)
    self:updateBackButton(menu_instance)

    -- Save navigation state after showing menu
    self:saveNavigationState()
end

function RSSReader:goBack()
    if #self.history == 0 then
        if self.current_menu_info and self.current_menu_info.menu then
            local menu = self.current_menu_info.menu
            if menu and menu._rss_feed_node then
                self:handleFeedMenuExit(menu)
            end
            UIManager:close(self.current_menu_info.menu)
            self.current_menu_info = nil
        end
        self:leaveArticleUnderneath()
        return
    end

    local reopen = table.remove(self.history)
    local current = self.current_menu_info
    self.closing_for_navigation = true
    if current and current.menu then
        if current.menu._rss_feed_node then
            self:handleFeedMenuExit(current.menu)
        end
        UIManager:close(current.menu)
    end
    self.closing_for_navigation = false
    self.current_menu_info = nil

    if reopen then
        reopen()
    end
end

function RSSReader:openAccountList(opts)
    opts = opts or {}

    self.root_reopen = function()
        self:openAccountList({ skip_restore = true })
    end

    -- "Open on startup": a fresh open goes to the picked feed/folder instead
    -- of restoring the last position. Coming back from an article
    -- (force_restore) still restores, that is where the user was reading.
    local start_account, start_target
    if not opts.skip_restore and not opts.force_restore then
        start_account, start_target = self:getStartTarget()
    end

    if not opts.skip_restore and not start_account then
        -- Try to restore previous state first.
        -- force_restore ignores the freshness window: it is used when coming
        -- back from an article that was opened *from* this list, where reading
        -- for more than FEED_STATE_MAX_AGE_SECONDS is entirely normal and
        -- dropping the user at the account list would be the wrong answer.
        local saved_state = self:loadNavigationState()
        if saved_state and (opts.force_restore or self:isFeedStateRecent(saved_state))
                and self:restoreNavigationState(saved_state) then
            return
        end
    end

    local accounts = self.accounts:getAccounts()
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
    local entries = builder:buildAccountEntries(accounts, function(account)
        self:openAccount(account)
    end)

    if #entries == 0 then
        UIManager:show(InfoMessage:new{
            text = _("No RSS accounts available."),
        })
        return
    end

    local menu_instance
    menu_instance = Menu:new{
        title = _("RSS Accounts"),
        item_table = entries,
    }
    self:showMenu(menu_instance, function()
        self:openAccountList({ skip_restore = true })
    end, { reset_history = true })

    -- Opened over the account list, so Back still walks up to it.
    if start_account then
        self:openAccount(start_account, { start_target = start_target })
    end
end

-- Settings > Open on startup: the target and its account, if that still exists.
function RSSReader:getStartTarget()
    local target = require("rssreader_menu_utils").getStartTarget()
    if not target then
        return nil
    end
    for _i, account in ipairs(self.accounts:getAccounts() or {}) do
        if account.name == target.account then
            return account, target
        end
    end
    return nil
end

function RSSReader:openAccount(account, opts)
    if not account then
        return
    end
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
    builder:openAccount(self, account, opts)
end

function RSSReader:addLinkDialogButtons()
    if not (self.ui and self.ui.link and self.ui.link.addToExternalLinkDialog) then
        return
    end
    
    local utils = require("rssreader_menu_utils")
    local builder = MenuBuilder:new{ accounts = self.accounts, reader = self }
    
    self.ui.link:addToExternalLinkDialog("70_open_sanitized_rssreader", function(external_dialog, link_url)
        return {
            text = _("Open Sanitized"),
            background = Blitbuffer.COLOR_WHITE,
            callback = function()
                UIManager:close(external_dialog)
                utils.openSanitizedLink(link_url, builder, function(path, err)
                    if err then
                        UIManager:show(InfoMessage:new{
                            text = string.format(_("Failed to open link: %s"), err),
                        })
                    end
                end)
            end,
            show_in_dialog_func = function()
                return G_reader_settings:nilOrTrue("rssreader_link_popup_show_open_sanitized")
            end,
        }
    end)
    
    self.ui.link:addToExternalLinkDialog("71_save_sanitized_rssreader", function(external_dialog, link_url)
        local show_save = G_reader_settings:readSetting("rssreader_link_popup_show_save_sanitized")
        if show_save == nil then show_save = true end
        
        return {
            text = _("Save Sanitized"),
            background = Blitbuffer.COLOR_WHITE,
            callback = function()
                UIManager:close(external_dialog)
                utils.saveSanitizedLink(link_url, builder)
            end,
            show_in_dialog_func = function()
                return show_save
            end,
        }
    end)
end

return RSSReader
