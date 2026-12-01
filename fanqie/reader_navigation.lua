local ok_gettext, gettext = pcall(require, "gettext")
local _ = ok_gettext and gettext or function(text) return text end

local ok_UIManager, UIManager = pcall(require, "ui/uimanager")
local ok_InfoMessage, InfoMessage = pcall(require, "ui/widget/infomessage")

local ok_Log, Log = pcall(require, "fanqie.logger")
local ok_state, _state = pcall(require, "fanqie.state")

local ReaderNavigation = {}

-- ---------------------------------------------------------------------------
-- ⚠️ 本文件只剩 onStartOfBook 一个方法，其余 15 个已删除（2026-12-01）。
-- 原因：main.lua 在末尾（3288~4035 区间）用同名方法覆盖了 ReaderNavigation 的
-- 混入实现，navigateToChapter / preDownloadChapters / syncCurrentProgress /
-- retryPendingProgress / openBook / onPageUpdate / onEndOfBook / onCloseDocument /
-- onClose / onCloseWidget / onShowFanQieToc / onShowFanQieBookshelf / openChapter /
-- showReaderUI / getCurrentPageProgress 三者全部永不执行（共 502 行死代码）。
-- 其中 onEndOfBook 旧版用 UIManager:scheduleIn 上报进度，新版走 Async 子进程，
-- 两份行为已不同 —— 谁改这里都不会生效，属"改错文件"陷阱，故整体删除。
-- 生效实现见 main.lua。真正的入口只剩 onStartOfBook（下方）。
-- ---------------------------------------------------------------------------

function ReaderNavigation:onStartOfBook()
    if Log then Log.info("fanqie onStartOfBook called") end

    if not _state.current_book or not _state.current_chapters then
        if Log then Log.info("fanqie onStartOfBook: current_book or current_chapters is nil") end
        return false
    end

    local is_fanqie = self:isCurrentDocFanqie()
    if Log then Log.info("fanqie onStartOfBook: is_fanqie=", is_fanqie) end

    if not is_fanqie then
        return false
    end

    local current_idx = _state.current_chapter_index or 0
    local chapters = _state.current_chapters
    local book = _state.current_book

    if Log then Log.info("fanqie onStartOfBook: current_idx=", current_idx, "total_chapters=", #chapters) end

    if current_idx <= 1 then
        UIManager:show(InfoMessage:new{
            text = _("已经是第一章了"),
            timeout = 3,
        })
        return true
    end

    local prev_idx = current_idx - 1
    local prev_chapter = chapters[prev_idx]
    if not prev_chapter then
        return true
    end

    self:navigateToChapter(book, chapters, prev_idx, {
        error_message = "加载上一章失败:\n%1",
        after_navigate = function()
            self:syncCurrentProgress()
            self:preDownloadChapters(book, chapters, prev_idx)
            self:retryPendingProgress()
        end,
    })

    return true
end

return ReaderNavigation

