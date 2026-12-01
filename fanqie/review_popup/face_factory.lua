--[[--
Thought popup face factory.

Builds KOReader FontFaceObj tables directly:

  * primary face: the document font (real font file resolved through
    cre.getFontFaceFilenameAndFaceIndex), or the built-in Noto Sans family
    when no document font is available;
  * fallback chain: NotoSansCJKsc -> ... -> NotoEmoji prefilled into
    face.fallbacks; xtext (HarfBuzz) switches fonts per glyph automatically,
    so emoji never needs per-character spans.

Faces are cached process-wide by (doc_font_name, size, variant); glyph bitmaps
are cached by KOReader's Fontcache, so after the first popup there is no font
file I/O.

The face table mirrors Font:getAdjustedFace's clone (frontend/ui/font.lua);
prefilling fallbacks short-circuits font.lua's name-based resolution
(_getFallbackFont checks face_obj.fallbacks[num] first).
--]]

local FontList = require("fontlist")
local Freetype = require("ffi/freetype")
local logger = require("fanqie.logger")

local FaceFactory = {
    initialized = false,
    emoji_path = nil,
    font_paths_cache = {},
    face_cache = {},
    fallback_cache = {}, -- path|size -> FontFaceObj (fallback faces shared across variants)
}

-- Size variants (relative to the base size, which equals the body font size).
-- 一级正文 0.93，二级正文 0.90（比一级略小一点）。
-- 「展开 N 条回复」是**可点控件**，跟一级正文同号（0.93），不跟作者行 ——
-- 这样调作者名字号时它不用跟着动，也不至于小到不好点。未登记 variant 时
-- getFace 会兜底成 1.0，反而比一级正文还大，所以必须显式登记。
--
-- 作者行比正文小一档：名字（· 用户名 · ♥ N）只是身份标签，和正文同号会跟
-- 评论内容抢注意力，压小之后「谁说的 / 说了什么」的层级才立得住。
-- ⚠️ 改 meta 时必须同步看 reply_meta：二级作者行要比一级作者行更小，
--    否则回复里的名字反而比一级评论的名字更大，层级倒挂。
--    只想要「再小一点」就动这两行，正文（content/reply）不要碰。
FaceFactory.VARIANTS = {
    content      = 0.93,  -- thought body
    quote        = 0.93,  -- quoted abstract (italic, gray)
    meta         = 0.86,  -- 一级评论作者行（用户名 · ♥）：比正文小一档
    reply_meta   = 0.84,  -- 二级评论作者行：比一级作者行再小半档
    reply        = 0.90,  -- 二级评论正文：字体同 content，字号略小
    reply_toggle = 0.93,  -- 「展开/收起 N 条回复」：跟一级正文同号（可点控件，别太小）
}

-- 仿粗强度：只有档 1/2 用仿粗，档 3 直接换真粗体文件。
-- 档 1 对应 cre 的 450，视觉上只是一点点压深，不能给 3/8。
local SYNTH_BOLD_FACTORS = { [1] = 0.10, [2] = 0.18 }

-- 面对象缓存上限。FaceFactory 是模块级（进程内唯一），face_cache 里的 FT_Face
-- 是 C 对象，被这张表持有时 Lua GC 收不到；key 里带字体名和字号，所以反复调
-- 字号、或翻字体各不相同的书，老 key 会一直留着。
--
-- 正常情况只占 6 个（6 个 variant × 当前那一档字重），碰不到上限；只有"试过
-- 很多档字号 × 很多本书"才会涨。超限就整表重建 —— Lua hash 表没有顺序，挑
-- 「最旧的一个」去淘汰反而更费事，而当前这一屏用到的组合下一次弹窗就会填回来。
local FACE_CACHE_MAX = 48

--- 把阅读器的「字重」映射成弹框的仿粗档位：
---   0 常规 / 1 轻仿粗 / 2 中仿粗 / 3 真粗体文件
---
--- ⚠️ 只跟「字重」，**不跟对比度**。KOReader 的对比度是栅格层面的 gamma
--- 曲线（只改笔画边缘的灰度过渡），不是笔画粗细；拿它去加仿粗会让整片
--- 变黑变糊。weread 的想法弹窗同样不做这件事。
---
--- cre 的换算（credocument.lua:setFontBaseWeight）是 `400 + weight*100`，
--- 因此 0→400、+½→450、+1→500、+1½→550、+3→700。字体列表里只有
--- 400 与 700 两档实体（engineInit 会 regularize），中间的 450/500/550
--- 在正文里只是「稍微压深」，所以这里必须给很轻的仿粗，不能一步跳到 3/8。
function FaceFactory.resolveBoldLevel(weight)
    local w = tonumber(weight) or 0
    if w <= 0 then return 0 end
    if w < 1 then return 1 end      -- +½  = 450：极轻
    if w < 3 then return 2 end      -- +1 / +1½ = 500 / 550
    return 3                        -- +3  = 700：正文用的是真粗体，弹框也用真粗体
end

--- crengine 的「对比度」在设置里存的是**索引**（0 起，对应 GammaGen 表），
--- 不是 gamma 值：0 → 0.3，15 → 1.0（默认），25 → 1.45，56 → 15。
--- 直接把索引当 gamma 值判断会永远命中「高对比」（15 >= 1.25），
--- 段评就会全篇多一层标准仿粗，比正文还黑。
local GAMMA_BY_INDEX = {
    0.3, 0.35, 0.4, 0.45, 0.5, 0.55, 0.6, 0.65, 0.7, 0.75, 0.8, 0.85, 0.9,
    0.95, 0.98, 1, 1.02, 1.05, 1.1, 1.15, 1.2, 1.25, 1.3, 1.35, 1.4, 1.45,
    1.5, 1.6, 1.7, 1.8, 1.9, 2, 2.1, 2.2, 2.3, 2.4, 2.5, 2.6, 2.7, 2.8, 2.9,
    3, 3.5, 4, 4.5, 5, 5.5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
}

--- 对比度索引 -> gamma 值。默认索引 15（= 1.0）对应「不调对比度」。
function FaceFactory.gammaIndexToValue(index)
    index = math.floor(tonumber(index) or 15)
    if index < 0 then index = 0 end
    if index > #GAMMA_BY_INDEX - 1 then index = #GAMMA_BY_INDEX - 1 end
    return GAMMA_BY_INDEX[index + 1]
end

function FaceFactory:init()
    if self.initialized then return end
    -- The cre engine resolves document font file paths.
    pcall(function()
        require("document/credocument"):engineInit()
    end)
    self:findEmojiFont()
    self.initialized = true
end

--- Locate the NotoEmoji font shipped with the plugin (it lives outside
--- KOReader's font scan directories).
function FaceFactory:findEmojiFont()
    if self.emoji_path then return self.emoji_path end

    local ffiutil = require("ffi/util")
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")

    local function resolve(path)
        if not path then return nil end
        if ok_lfs and lfs.attributes(path, "mode") ~= "file" then return nil end
        if ffiutil.realpath then
            return ffiutil.realpath(path) or path
        end
        return path
    end

    local candidates = {
        "plugins/fanqie.koplugin/fonts/NotoEmoji-Regular.ttf",
    }
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds then
        candidates[#candidates + 1] = DataStorage:getDataDir()
            .. "/plugins/fanqie.koplugin/fonts/NotoEmoji-Regular.ttf"
    end
    for _, path in ipairs(candidates) do
        local abs = resolve(path)
        if abs then
            self.emoji_path = abs
            logger.info("thought popup emoji font:", abs)
            return self.emoji_path
        end
    end

    -- 候选目录：KOReader 数据目录下的 fonts 是跨平台通用的，放最前；
    -- /mnt/us/fonts 仅 Kindle 存在，/usr/share/fonts/truetype 仅桌面 Linux 存在。
    local font_dirs = { "/mnt/us/fonts/", "/usr/share/fonts/truetype/" }
    local ok_ds, DataStorage = pcall(require, "datastorage")
    if ok_ds and DataStorage and DataStorage.getFullDataDir then
        local ok_dir, data_dir = pcall(DataStorage.getFullDataDir, DataStorage)
        if ok_dir and data_dir then
            table.insert(font_dirs, 1, data_dir .. "/fonts/")
        end
    end
    for _, dir in ipairs(font_dirs) do
        local fp = dir .. "NotoEmoji-Regular.ttf"
        if ok_lfs and lfs.attributes(fp, "mode") == "file" then
            self.emoji_path = fp
            logger.info("thought popup emoji font:", fp)
            return self.emoji_path
        end
    end

    -- 最后兜底：借用同机已装的微信读书插件自带的同一份字体（同款 NotoEmoji，
    -- OFL 许可）。只读不写，装了就用、没装就跳过，不构成功能依赖。
    local borrowed = {
        "plugins/weread.koplugin/fonts/NotoEmoji-Regular.ttf",
    }
    if ok_ds and DataStorage and DataStorage.getDataDir then
        local ok_dir2, dd = pcall(DataStorage.getDataDir, DataStorage)
        if ok_dir2 and dd then
            borrowed[#borrowed + 1] = dd .. "/plugins/weread.koplugin/fonts/NotoEmoji-Regular.ttf"
        end
    end
    for _, path in ipairs(borrowed) do
        local abs = resolve(path)
        if abs then
            self.emoji_path = abs
            logger.info("thought popup emoji font (borrowed):", abs)
            return self.emoji_path
        end
    end

    -- 拿不到就明确记一条：此时 emoji 会显示成空白/豆腐块，正文不受影响。
    logger.warn("thought popup emoji font not found; emoji will not render")
    return nil
end

--- Real font files of the document font, cached by font name.
--- @param doc_font_name string|nil
--- @return table[] { { path=string, bold=bool, italic=bool }, ... }
function FaceFactory:getFontPaths(doc_font_name)
    if not doc_font_name then return {} end
    if self.font_paths_cache[doc_font_name] then
        return self.font_paths_cache[doc_font_name]
    end

    local paths = {}
    local ok, cre = pcall(function()
        return require("document/credocument"):engineInit()
    end)
    if ok and cre and type(cre.getFontFaceFilenameAndFaceIndex) == "function" then
        local seen = {}
        for i = 1, 4 do
            local bold = i >= 3
            local italic = i == 2 or i == 4
            local font_path = cre.getFontFaceFilenameAndFaceIndex(doc_font_name, bold, italic)
            if font_path and not seen[font_path] then
                seen[font_path] = true
                paths[#paths + 1] = { path = font_path, bold = bold, italic = italic }
            end
        end
    end

    self.font_paths_cache[doc_font_name] = paths
    return paths
end

--- Hand-built FontFaceObj (modeled on Font:getAdjustedFace's clone): fonts resolve via
--- fontdir then a FontList scan, fallbacks prefilled so xtext skips the name lookup.
--- Built by hand because Font:getFace rescales size by DPI again → glyphs 2x too large.
local function resolveBundledFont(fontname)
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    local path = FontList.fontdir and (FontList.fontdir .. "/" .. fontname)
    if path and ok_lfs and lfs.attributes(path, "mode") == "file" then
        return path
    end
    local fonts = FontList:getFontList()
    if fonts then
        for _, fp in ipairs(fonts) do
            if fp:find(fontname, 1, true) then
                return fp
            end
        end
    end
    return nil
end

--- @param embolden_factor number|nil 仿粗强度；nil 表示常规字重
--- @param is_real_bold boolean|nil true 表示用的是字体自带的粗体文件（700），
---        不做仿粗，直接按真粗体字形渲染。
function FaceFactory:_buildFace(path, size, embolden_factor, is_real_bold)
    if not path or not size or size <= 0 then return nil end
    local ok, ftsize = pcall(Freetype.newFaceSize, path, size)
    if not ok or not ftsize then
        logger.warn("thought popup failed to open font:", path, ftsize)
        return nil
    end
    -- 仿粗的加粗强度（上游 Font:getAdjustedFace 同款）；老版本 FreeType
    -- 包装没有这个方法，取不到就留空（xtext 会退回普通仿粗）。
    local half
    if embolden_factor then
        local ok_emb, v = pcall(function()
            return ftsize:getEmboldenHalfStrength(embolden_factor)
        end)
        half = ok_emb and v or nil
    end
    -- ⚠️ hash 必须带仿粗强度：RenderText:getGlyphByIndex 的字形缓存键是
    --    face.hash + bold 布尔值，轻仿粗和标准仿粗都是 bold=true，不带强度
    --    就会互相串用（轻档拿到粗档的字形）。
    local hash = path .. "|" .. size
    if embolden_factor then
        hash = string.format("%s|emb%.3f", hash, embolden_factor)
    end
    if is_real_bold then
        hash = hash .. "|realbold"
    end
    local face_obj = {
        orig_font = path,
        realname = path,
        size = size,
        orig_size = size,
        ftsize = ftsize,
        hash = hash,
        is_real_bold = is_real_bold == true,
        embolden_half_strength = half,
        synth_bold = half ~= nil,
        hb_features = { "+kern", "+liga" },
    }
    face_obj.fallbacks = {}
    face_obj.getFallbackFont = function(num)
        if not num or num == 0 then return face_obj end
        if face_obj.fallbacks[num] ~= nil then
            return face_obj.fallbacks[num]
        end
        return false -- chain end
    end
    return face_obj
end

--- Fallback faces are shared process-wide: one FT face per (path, size, 仿粗强度).
--- 仿粗链要跟着主字体走，否则中文全落在回退字体上，加粗会失效。
function FaceFactory:_getFallbackFace(path, size, embolden_factor)
    if not path or not size or size <= 0 then return nil end
    local key = string.format("%s|%d|%s", path, size, tostring(embolden_factor))
    local cached = self.fallback_cache[key]
    if cached then return cached end
    local face = self:_buildFace(path, size, embolden_factor)
    if face then
        self.fallback_cache[key] = face
    end
    return face
end

--- 字体回退链（命中即用，缺字体则静默跳过）。对齐 KOReader 的 Font.fallbacks：
--- FreeSans/FreeSerif 负责 ▸ U+25B8、♥、箭头与 𝓕 这类少见符号。
--- ⚠️ NotoEmoji 必须放链尾：xtext 的回退是 cluster 级的，放在链中会让
---    与组合符同簇的 emoji 逐级退化成一串豆腐块，放最后才由它兜住。
--- xtext 最多 16 个字体（含主字体），本链 9 个。
local FALLBACK_FONT_NAMES = {
    "FreeSans.ttf",
    "NotoSansCJKsc-Regular.otf",
    "freefont/FreeSerif.ttf",
    "nerdfonts/symbols.ttf",
    "NotoSansTibetan-Regular.ttf",
    "NotoSansEgyptianHieroglyphs-Regular.ttf",
    "NotoSansBrahmi-Regular.ttf",
    "NotoSansSymbols2-Regular.ttf",
    "NotoEmoji-Regular.ttf", -- special: resolved via self.emoji_path; must stay last
}

function FaceFactory:_addFallbacks(face, size, embolden_factor)
    local fallbacks = {}
    local n = 0
    for _, fontname in ipairs(FALLBACK_FONT_NAMES) do
        local path
        if fontname == "NotoEmoji-Regular.ttf" then
            path = self.emoji_path
        else
            -- Hand-built (not Font:getFace): size is already DPI-scaled.
            path = resolveBundledFont(fontname)
        end
        if path then
            local fb = self:_getFallbackFace(path, size, embolden_factor)
            if fb then
                n = n + 1
                fallbacks[n] = fb
            end
        end
    end
    fallbacks[n + 1] = false -- explicit chain end
    face.fallbacks = fallbacks
end

--- Get a variant face (process-wide cache).
--- @param doc_font_name string|nil document font name (nil -> Noto Sans family)
--- @param size number DPI-scaled base size (i.e. doc_font_size)
--- @param variant string key of VARIANTS
--- @param bold_level number|nil 0/1/2, see resolveBoldLevel
function FaceFactory:getFace(doc_font_name, size, variant, bold_level)
    variant = variant or "content"
    bold_level = tonumber(bold_level) or 0
    local key = string.format("%s|%d|%s|%d", doc_font_name or "", size or 0, variant, bold_level)
    local cached = self.face_cache[key]
    if cached then return cached end

    local ratio = self.VARIANTS[variant] or 1.0
    local v_size = math.max(8, math.floor(size * ratio + 0.5))
    local face

    local paths = self:getFontPaths(doc_font_name)
    local regular, italic, bold_path
    for _, fp in ipairs(paths) do
        if fp.bold then
            -- 字体自带的粗体文件（700）：字重 +3 时直接用，和正文完全一致
            if not fp.italic and not bold_path then bold_path = fp.path end
        elseif fp.italic then
            if not italic then italic = fp.path end
        elseif not regular then
            regular = fp.path
        end
    end

    local prefer_italic = variant == "quote"
    local path = prefer_italic and (italic or regular) or (regular or italic)
    -- 档 3 = cre 的 700：换真粗体文件，不叠仿粗（否则会双重加粗）
    local use_real_bold = bold_level >= 3 and bold_path ~= nil
    if use_real_bold then
        path = bold_path
    end
    local synth = bold_level > 0 and not use_real_bold
    local factor = synth and SYNTH_BOLD_FACTORS[bold_level >= 2 and 2 or 1] or nil

    if path then
        face = self:_buildFace(path, v_size, factor, use_real_bold)
        if face then
            self:_addFallbacks(face, v_size, factor)
        end
    end

    -- Fallback when the document font cannot be resolved: use a bundled font
    -- (also hand-built to avoid the double DPI scaling).
    if not face then
        local fallback_path = resolveBundledFont(
            prefer_italic and "NotoSans-Italic.ttf" or "NotoSans-Regular.ttf")
            or resolveBundledFont("NotoSansCJKsc-Regular.otf")
        if fallback_path then
            face = self:_buildFace(fallback_path, v_size, factor)
            if face then
                self:_addFallbacks(face, v_size, factor)
            end
        end
    end

    if face then
        -- 写入前封顶：数一遍没几个 key，成本可忽略，且比维护计数器更不容易出错
        -- （计数器一旦和实际表内容不同步，就会永远不触发淘汰）。
        local n = 0
        for _ in pairs(self.face_cache) do n = n + 1 end
        if n >= FACE_CACHE_MAX then
            self:clearCache()
        end
        self.face_cache[key] = face
    end
    return face
end

function FaceFactory:clearCache()
    self.face_cache = {}
    self.fallback_cache = {}
    self.font_paths_cache = {}
end

return FaceFactory
