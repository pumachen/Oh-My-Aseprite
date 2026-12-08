-- Normal Map Palette Wheel Generator (Aseprite Extension, 1.3+)
-- Menu entry: View -> Normal Palette Generator
--
-- Features:
--   - Customizable radial and angular color counts
--   - Live interactive preview with direct click/drag FG (left) and BG (right) picking
--   - Hemisphere (linear R) and Equal Tilt Angle radial spacing
--   - OpenGL (+Y Up) and DirectX (-Y Up) conventions, custom Max Tilt & Rotation
--   - Generate Sprite (with auto-populated palette) and Apply to Active Sprite Palette
--   - Persistent settings via plugin.preferences
--
-- Optional CLI batch mode:
--   aseprite -b --script-param radial=6 --script-param angular=12 \
--     --script-param size=256 --script-param out=normal_wheel.png \
--     [--script-param palette_out=normal_wheel.gpl] \
--     --script normal-palette-generator/normal_palette_generator.lua

local TWO_PI = math.pi * 2.0
local atan2 = math.atan2 or math.atan
local rgba = app.pixelColor.rgba

local PREVIEW_SIZE = 220

local MODE_HEMISPHERE = "Hemisphere (Linear R)"
local MODE_EQUAL_ANGLE = "Equal Tilt Angle"

local Y_OPENGL = "OpenGL (+Y Up)"
local Y_DIRECTX = "DirectX (-Y Up)"

local BG_FLAT = "Flat Normal (#8080FF)"
local BG_TRANSPARENT = "Transparent"

local ORDER_BY_RING = "By Ring (Inner -> Outer)"
local ORDER_BY_SECTOR = "By Sector (Ramp)"

local DEFAULT_STATE = {
  radial = 6,
  angular = 12,
  size = 256,
  padding = 2,
  radial_mode = MODE_HEMISPHERE,
  max_tilt = 90,
  y_axis = Y_OPENGL,
  angle_offset = 0,
  bg_mode = BG_FLAT,
  palette_order = ORDER_BY_RING,
  fill_palette = true,
}

local function clamp(v, lo, hi)
  if v < lo then return lo end
  if v > hi then return hi end
  return v
end

local function snapZero(v)
  if math.abs(v) < 1e-12 then return 0.0 end
  return v
end

local function normalToU8(n)
  return clamp(math.floor((snapZero(n) * 0.5 + 0.5) * 255.0 + 0.5 + 1e-9), 0, 255)
end

local function formatHex(r, g, b)
  return string.format("#%02X%02X%02X", r, g, b)
end

local function parseInt(val, fallback, lo, hi)
  local n = tonumber(val)
  if not n then return fallback end
  n = math.floor(n + 0.5)
  if lo then n = math.max(lo, n) end
  if hi then n = math.min(hi, n) end
  return n
end

local function parseNum(val, fallback, lo, hi)
  local n = tonumber(val)
  if not n then return fallback end
  if lo then n = math.max(lo, n) end
  if hi then n = math.min(hi, n) end
  return n
end

local function oneOf(val, allowed, fallback)
  for i = 1, #allowed do
    if val == allowed[i] then return val end
  end
  return fallback
end

-- Precompute discrete normal table for all (ring, sector) pairs.
-- ring = 0 is the center flat normal (0, 0, 1).
-- ring = 1 .. radial-1 are outer rings; sector = 0 .. angular-1 start at 12 o'clock
-- plus angle_offset (clockwise).
local function buildColorTable(cfg)
  local radial = cfg.radial
  local angular = cfg.angular
  local maxRad = math.rad(cfg.max_tilt)
  local sinMax = math.sin(maxRad)
  local offsetRad = math.rad(cfg.angle_offset)
  local step = TWO_PI / angular
  local ySign = (cfg.y_axis == Y_DIRECTX) and -1.0 or 1.0
  local equalAngle = (cfg.radial_mode == MODE_EQUAL_ANGLE)

  local flatEntry = {
    r = 128, g = 128, b = 255, a = 255,
    px = rgba(128, 128, 255, 255),
    nx = 0.0, ny = 0.0, nz = 1.0,
    tilt = 0.0,
    azimuth = 0.0,
    ring = 0,
    sector = 0,
  }

  local tableByRing = {}
  tableByRing[0] = { [0] = flatEntry }

  if radial >= 2 then
    local invDenom = 1.0 / (radial - 1)
    for ring = 1, radial - 1 do
      local t = ring * invDenom
      local rho, nz, tiltDeg
      if equalAngle then
        local theta = t * maxRad
        rho = math.sin(theta)
        nz = math.cos(theta)
        tiltDeg = math.deg(theta)
      else
        rho = t * sinMax
        nz = math.sqrt(math.max(0.0, 1.0 - rho * rho))
        tiltDeg = math.deg(math.asin(clamp(rho, 0.0, 1.0)))
      end

      local row = {}
      for sector = 0, angular - 1 do
        local az = offsetRad + sector * step
        local ux = math.sin(az)
        local uy = math.cos(az)
        local nx = snapZero(rho * ux)
        local ny = snapZero(rho * uy * ySign)
        local nzc = snapZero(nz)
        local r = normalToU8(nx)
        local g = normalToU8(ny)
        local b = normalToU8(nzc)
        row[sector] = {
          r = r, g = g, b = b, a = 255,
          px = rgba(r, g, b, 255),
          nx = nx, ny = ny, nz = nzc,
          tilt = tiltDeg,
          azimuth = (math.deg(az) % 360.0),
          ring = ring,
          sector = sector,
        }
      end
      tableByRing[ring] = row
    end
  end

  local totalColors = (radial <= 1) and 1 or (1 + (radial - 1) * angular)

  return {
    flat = flatEntry,
    byRing = tableByRing,
    radial = radial,
    angular = angular,
    offsetRad = offsetRad,
    step = step,
    halfStep = step * 0.5,
    totalColors = totalColors,
  }
end

-- Sample which swatch sits at canvas coordinate (pxX, pxY) for an image of size (w, h).
-- Returns entry (table) or nil if outside the wheel circle.
local function sampleAtPixel(lut, w, h, padding, pxX, pxY)
  local cx = w * 0.5
  local cy = h * 0.5
  local radius = math.max(1.0, math.min(w, h) * 0.5 - padding)
  local dx = (pxX + 0.5) - cx
  local dyUp = cy - (pxY + 0.5)
  local dist2 = dx * dx + dyUp * dyUp
  if dist2 > radius * radius then
    return nil
  end
  if lut.radial <= 1 then
    return lut.flat
  end

  local dist = math.sqrt(dist2)
  local ring = math.floor((dist / radius) * lut.radial)
  if ring >= lut.radial then ring = lut.radial - 1 end
  if ring <= 0 then
    return lut.flat
  end

  local az = atan2(dx, dyUp)
  local rel = (az - lut.offsetRad + lut.halfStep) % TWO_PI
  local sector = math.floor(rel / lut.step) % lut.angular
  return lut.byRing[ring][sector]
end

-- Render the normal color wheel into an Aseprite RGB Image.
local function renderWheelImage(lut, size, padding, bgMode, drawChecker)
  local img = Image(size, size, ColorMode.RGB)
  local cx = size * 0.5
  local cy = size * 0.5
  local radius = math.max(1.0, size * 0.5 - padding)
  local radius2 = radius * radius
  local invRadius = 1.0 / radius

  local radial = lut.radial
  local angular = lut.angular
  local offsetRad = lut.offsetRad
  local step = lut.step
  local halfStep = lut.halfStep
  local byRing = lut.byRing
  local flatPx = lut.flat.px

  local isTransparent = (bgMode == BG_TRANSPARENT)
  local bgPx = isTransparent and rgba(0, 0, 0, 0) or flatPx
  local ckA = rgba(96, 96, 96, 255)
  local ckB = rgba(128, 128, 128, 255)

  for y = 0, size - 1 do
    local dyUp = cy - (y + 0.5)
    local dy2 = dyUp * dyUp
    local yBit = drawChecker and (math.floor(y / 8) % 2) or 0
    for x = 0, size - 1 do
      local dx = (x + 0.5) - cx
      local dist2 = dx * dx + dy2
      if dist2 > radius2 then
        if drawChecker and isTransparent then
          local cBit = (math.floor(x / 8) + yBit) % 2
          img:drawPixel(x, y, cBit == 0 and ckA or ckB)
        else
          img:drawPixel(x, y, bgPx)
        end
      elseif radial <= 1 then
        img:drawPixel(x, y, flatPx)
      else
        local dist = math.sqrt(dist2)
        local ring = math.floor(dist * invRadius * radial)
        if ring >= radial then ring = radial - 1 end
        if ring <= 0 then
          img:drawPixel(x, y, flatPx)
        else
          local az = atan2(dx, dyUp)
          local rel = (az - offsetRad + halfStep) % TWO_PI
          local sector = math.floor(rel / step) % angular
          img:drawPixel(x, y, byRing[ring][sector].px)
        end
      end
    end
  end

  return img
end

-- Build an ordered Aseprite Palette containing every swatch in the wheel.
local function buildPalette(lut, paletteOrder)
  local list = {}
  list[#list + 1] = lut.flat

  if lut.radial >= 2 then
    if paletteOrder == ORDER_BY_SECTOR then
      for sector = 0, lut.angular - 1 do
        for ring = 1, lut.radial - 1 do
          list[#list + 1] = lut.byRing[ring][sector]
        end
      end
    else
      for ring = 1, lut.radial - 1 do
        for sector = 0, lut.angular - 1 do
          list[#list + 1] = lut.byRing[ring][sector]
        end
      end
    end
  end

  local pal = Palette(#list)
  for i = 1, #list do
    local e = list[i]
    pal:setColor(i - 1, Color{ r = e.r, g = e.g, b = e.b, a = 255 })
  end
  return pal
end

-- Generate a new Aseprite sprite with the wheel and optional populated palette.
local function generateSprite(cfg)
  local lut = buildColorTable(cfg)
  local img = renderWheelImage(lut, cfg.size, cfg.padding, cfg.bg_mode, false)
  local spr = Sprite(cfg.size, cfg.size, ColorMode.RGB)
  spr.filename = string.format("normal_wheel_%dr_%da.aseprite", cfg.radial, cfg.angular)

  local layer = spr.layers[1]
  layer.name = "Normal Wheel"
  local cel = spr.cels[1] or spr:newCel(layer, 1)
  cel.image = img

  if cfg.fill_palette then
    spr:setPalette(buildPalette(lut, cfg.palette_order))
  end

  return spr, lut
end

-- State & preference helpers
local function loadState(prefs)
  local s = {}
  for k, v in pairs(DEFAULT_STATE) do s[k] = v end
  if not prefs then return s end

  s.radial = parseInt(prefs.radial, s.radial, 1, 32)
  s.angular = parseInt(prefs.angular, s.angular, 1, 72)
  s.size = parseInt(prefs.size, s.size, 8, 4096)
  s.padding = parseInt(prefs.padding, s.padding, 0, math.floor(s.size * 0.45))
  s.max_tilt = parseNum(prefs.max_tilt, s.max_tilt, 1, 90)
  s.angle_offset = parseNum(prefs.angle_offset, s.angle_offset, -180, 180)
  s.radial_mode = oneOf(prefs.radial_mode, { MODE_HEMISPHERE, MODE_EQUAL_ANGLE }, s.radial_mode)
  s.y_axis = oneOf(prefs.y_axis, { Y_OPENGL, Y_DIRECTX }, s.y_axis)
  s.bg_mode = oneOf(prefs.bg_mode, { BG_FLAT, BG_TRANSPARENT }, s.bg_mode)
  s.palette_order = oneOf(prefs.palette_order, { ORDER_BY_RING, ORDER_BY_SECTOR }, s.palette_order)
  if type(prefs.fill_palette) == "boolean" then
    s.fill_palette = prefs.fill_palette
  end
  return s
end

local function saveState(prefs, s)
  if not prefs or not s then return end
  for k, v in pairs(s) do
    prefs[k] = v
  end
end

-- Interactive GUI Dialog (single-instance toggleable from View -> Normal Palette Generator)
local activeDlg = nil
local activeState = nil

local function openDialog(plugin)
  if activeDlg then
    activeDlg:close()
    activeDlg = nil
    return
  end

  local prefs = plugin and plugin.preferences or nil
  local state = loadState(prefs)
  activeState = state

  local cachedLut = buildColorTable(state)
  local selectedEntry = nil
  local dragButton = nil
  local dlg = nil

  local function calcPreviewPad()
    local pad = math.floor((state.padding / math.max(1, state.size)) * PREVIEW_SIZE + 0.5)
    return clamp(pad, 0, math.floor(PREVIEW_SIZE * 0.4))
  end

  local cachedPreview = renderWheelImage(cachedLut, PREVIEW_SIZE, calcPreviewPad(), state.bg_mode, true)

  local function formatSwatchInfo(e)
    if not e then
      return "Click wheel: Left=FG  Right=BG"
    end
    local ringLabel = (e.ring == 0)
      and "Center (Flat)"
      or string.format("R%d/%d S%d/%d", e.ring, state.radial - 1, e.sector + 1, state.angular)
    return string.format(
      "%s | %s (%d,%d,%d)",
      ringLabel, formatHex(e.r, e.g, e.b), e.r, e.g, e.b
    )
  end

  local function formatNormalInfo(e)
    if not e then
      return "N(0.00, 0.00, +1.00) | Tilt 0.0 deg"
    end
    return string.format(
      "N(%+.2f, %+.2f, %+.2f) | Tilt %.1f deg",
      e.nx, e.ny, e.nz, e.tilt
    )
  end

  local function rebuildPreview()
    cachedLut = buildColorTable(state)
    cachedPreview = renderWheelImage(cachedLut, PREVIEW_SIZE, calcPreviewPad(), state.bg_mode, true)
    if dlg then
      local ringDesc = (state.radial <= 1)
        and "1 color (Center only)"
        or string.format("%d colors (1 + %d x %d)", cachedLut.totalColors, state.radial - 1, state.angular)
      dlg:modify{ id = "summary", text = ringDesc }
      dlg:repaint()
    end
  end

  local function syncStateFromDialog()
    if not dlg then return end
    local d = dlg.data
    state.radial = parseInt(d.radial, state.radial, 1, 32)
    state.angular = parseInt(d.angular, state.angular, 1, 72)
    state.size = parseInt(d.size, state.size, 8, 4096)
    state.padding = parseInt(d.padding, state.padding, 0, math.floor(state.size * 0.45))
    state.max_tilt = parseNum(d.max_tilt, state.max_tilt, 1, 90)
    state.angle_offset = parseNum(d.angle_offset, state.angle_offset, -180, 180)
    state.radial_mode = d.radial_mode or state.radial_mode
    state.y_axis = d.y_axis or state.y_axis
    state.bg_mode = d.bg_mode or state.bg_mode
    state.palette_order = d.palette_order or state.palette_order
    state.fill_palette = (d.fill_palette == true)
    saveState(prefs, state)
    rebuildPreview()
  end

  local function pickAtPreview(x, y, button)
    if not cachedLut then return end
    local entry = sampleAtPixel(cachedLut, PREVIEW_SIZE, PREVIEW_SIZE, calcPreviewPad(), x, y)
    if not entry then
      if state.bg_mode == BG_FLAT then
        entry = cachedLut.flat
      else
        return
      end
    end

    selectedEntry = entry
    local col = Color{ r = entry.r, g = entry.g, b = entry.b, a = 255 }
    if button == MouseButton.RIGHT then
      app.bgColor = col
    else
      app.fgColor = col
    end

    if dlg then
      dlg:modify{ id = "info_color", text = formatSwatchInfo(entry) }
      dlg:modify{ id = "info_normal", text = formatNormalInfo(entry) }
      dlg:repaint()
    end
  end

  dlg = Dialog{
    title = "Normal Palette Generator",
    onclose = function()
      saveState(prefs, state)
      if activeDlg == dlg then
        activeDlg = nil
      end
    end,
  }

  dlg:canvas{
    id = "preview",
    width = PREVIEW_SIZE,
    height = PREVIEW_SIZE,
    onpaint = function(ev)
      local gc = ev.context
      if cachedPreview then
        gc:drawImage(cachedPreview, 0, 0)
      end
      if selectedEntry then
        local sw = 18
        local sx = PREVIEW_SIZE - sw - 4
        local sy = PREVIEW_SIZE - sw - 4
        gc.color = Color{ r = 0, g = 0, b = 0, a = 255 }
        gc:fillRect(Rectangle(sx - 2, sy - 2, sw + 4, sw + 4))
        gc.color = Color{ r = 255, g = 255, b = 255, a = 255 }
        gc:fillRect(Rectangle(sx - 1, sy - 1, sw + 2, sw + 2))
        gc.color = Color{ r = selectedEntry.r, g = selectedEntry.g, b = selectedEntry.b, a = 255 }
        gc:fillRect(Rectangle(sx, sy, sw, sw))
      end
    end,
    onmousedown = function(ev)
      dragButton = ev.button
      pickAtPreview(ev.x, ev.y, ev.button)
    end,
    onmousemove = function(ev)
      if dragButton then
        pickAtPreview(ev.x, ev.y, dragButton)
      end
    end,
    onmouseup = function()
      dragButton = nil
    end,
  }

  dlg:label{ id = "info_color", text = formatSwatchInfo(nil) }
  dlg:newrow()
  dlg:label{ id = "info_normal", text = formatNormalInfo(nil) }

  dlg:separator{ text = "Wheel Subdivisions" }

  dlg:slider{
    id = "radial",
    label = "Radial Colors:",
    min = 1,
    max = 32,
    value = state.radial,
    onchange = syncStateFromDialog,
  }

  dlg:slider{
    id = "angular",
    label = "Angular Colors:",
    min = 1,
    max = 72,
    value = state.angular,
    onchange = syncStateFromDialog,
  }

  local initialSummary = (state.radial <= 1)
    and "1 color (Center only)"
    or string.format("%d colors (1 + %d x %d)", cachedLut.totalColors, state.radial - 1, state.angular)

  dlg:label{
    id = "summary",
    label = "Total Swatches:",
    text = initialSummary,
  }

  dlg:separator{ text = "Normal Projection" }

  dlg:combobox{
    id = "radial_mode",
    label = "Radial Spacing:",
    option = state.radial_mode,
    options = { MODE_HEMISPHERE, MODE_EQUAL_ANGLE },
    onchange = syncStateFromDialog,
  }

  dlg:slider{
    id = "max_tilt",
    label = "Max Tilt (deg):",
    min = 1,
    max = 90,
    value = state.max_tilt,
    onchange = syncStateFromDialog,
  }

  dlg:combobox{
    id = "y_axis",
    label = "Y-Axis:",
    option = state.y_axis,
    options = { Y_OPENGL, Y_DIRECTX },
    onchange = syncStateFromDialog,
  }

  dlg:slider{
    id = "angle_offset",
    label = "Rotation (deg):",
    min = -180,
    max = 180,
    value = state.angle_offset,
    onchange = syncStateFromDialog,
  }

  dlg:separator{ text = "Output" }

  dlg:number{
    id = "size",
    label = "Canvas Size (px):",
    text = tostring(state.size),
    decimals = 0,
    onchange = syncStateFromDialog,
  }

  dlg:number{
    id = "padding",
    label = "Padding (px):",
    text = tostring(state.padding),
    decimals = 0,
    onchange = syncStateFromDialog,
  }

  dlg:combobox{
    id = "bg_mode",
    label = "Background:",
    option = state.bg_mode,
    options = { BG_FLAT, BG_TRANSPARENT },
    onchange = syncStateFromDialog,
  }

  dlg:combobox{
    id = "palette_order",
    label = "Palette Order:",
    option = state.palette_order,
    options = { ORDER_BY_RING, ORDER_BY_SECTOR },
    onchange = syncStateFromDialog,
  }

  dlg:check{
    id = "fill_palette",
    label = "Sprite Palette:",
    text = "Auto-fill generated sprite palette",
    selected = state.fill_palette,
    onchange = syncStateFromDialog,
  }

  dlg:separator()

  dlg:button{
    id = "btn_generate",
    text = "Generate Sprite",
    focus = true,
    onclick = function()
      syncStateFromDialog()
      generateSprite(state)
      app.refresh()
    end,
  }

  dlg:button{
    id = "btn_palette",
    text = "Apply to Palette",
    onclick = function()
      syncStateFromDialog()
      local spr = app.activeSprite
      if not spr then
        app.alert("No active sprite to apply palette to.")
        return
      end
      local lut = buildColorTable(state)
      local pal = buildPalette(lut, state.palette_order)
      app.transaction("Apply Normal Map Palette", function()
        spr:setPalette(pal)
      end)
      app.refresh()
    end,
  }

  dlg:button{
    id = "btn_close",
    text = "Close",
    onclick = function()
      dlg:close()
    end,
  }

  activeDlg = dlg
  dlg:show{ wait = false }
end

-- Headless batch mode (for CLI rendering or automated verification).
local function runBatch()
  local p = app.params or {}
  local radialMode = MODE_HEMISPHERE
  if p.mode == "angle" or p.mode == "equal_angle" then
    radialMode = MODE_EQUAL_ANGLE
  end
  local yAxis = Y_OPENGL
  if p.y_axis == "dx" or p.y_axis == "directx" then
    yAxis = Y_DIRECTX
  end
  local bgMode = BG_FLAT
  if p.bg == "transparent" then
    bgMode = BG_TRANSPARENT
  end
  local palOrder = ORDER_BY_RING
  if p.palette_order == "sector" then
    palOrder = ORDER_BY_SECTOR
  end

  local cfg = {
    radial = parseInt(p.radial, 6, 1, 64),
    angular = parseInt(p.angular, 12, 1, 360),
    size = parseInt(p.size, 256, 8, 4096),
    padding = parseInt(p.padding, 2, 0, 2048),
    radial_mode = radialMode,
    max_tilt = parseNum(p.max_tilt, 90, 1, 90),
    y_axis = yAxis,
    angle_offset = parseNum(p.angle_offset, 0, -360, 360),
    bg_mode = bgMode,
    palette_order = palOrder,
    fill_palette = true,
  }

  local spr, lut = generateSprite(cfg)
  if p.out and p.out ~= "" then
    spr:saveCopyAs(p.out)
  end
  if p.palette_out and p.palette_out ~= "" then
    spr.palettes[1]:saveAs(p.palette_out)
  end
  print(string.format(
    "OK radial=%d angular=%d colors=%d size=%d mode=%s y=%s bg=%s",
    cfg.radial, cfg.angular, lut.totalColors, cfg.size,
    cfg.radial_mode, cfg.y_axis, cfg.bg_mode
  ))
  spr:close()
end

-- Aseprite Extension Entry Points
function init(plugin)
  plugin:newCommand{
    id = "NormalPaletteGenerator",
    title = "Normal Palette Generator",
    group = "view_controls",
    onchecked = function()
      return activeDlg ~= nil
    end,
    onclick = function()
      openDialog(plugin)
    end,
  }
end

function exit(plugin)
  if activeState and plugin then
    saveState(plugin.preferences, activeState)
  end
  if activeDlg then
    activeDlg:close()
    activeDlg = nil
  end
end

-- Explicit CLI invocation only (never fires when Aseprite loads the extension)
if app.params and (app.params.batch or app.params.out) then
  runBatch()
end
