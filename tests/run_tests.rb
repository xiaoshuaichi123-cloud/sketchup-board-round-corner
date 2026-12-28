# encoding: UTF-8
# SketchUp 2026 实机测试脚本：通过 -RubyStartup 加载，结果写入 tests/test_log.txt
require 'sketchup.rb'

WORKSPACE = ENV['BRC_WORKSPACE'] || File.expand_path('..', File.dirname(File.expand_path(__FILE__)))
LOG_FILE = File.join(WORKSPACE, 'tests', 'test_log.txt')

def tlog(msg)
  File.open(LOG_FILE, 'a:UTF-8') { |f| f.puts(msg) }
end

def assert(cond, msg)
  raise "ASSERT FAILED: #{msg}" unless cond
end

def assert_in_delta(expected, actual, delta, msg)
  diff = (expected - actual).abs
  raise "ASSERT FAILED: #{msg} (expected=#{expected}, actual=#{actual}, diff=#{diff}, delta=#{delta})" unless diff <= delta
end

def clear_model(model)
  model.active_path = nil rescue nil
  model.select_tool(nil) rescue nil
  model.selection.clear rescue nil
  model.entities.clear!
  model.definitions.purge_unused rescue nil
  model.materials.purge_unused rescue nil
end

def build_board_group(model, w_mm, d_mm, t_mm, name: nil)
  g = model.entities.add_group
  f = g.entities.add_face([0, 0, 0], [w_mm.mm, 0, 0], [w_mm.mm, d_mm.mm, 0], [0, d_mm.mm, 0])
  f.pushpull(t_mm.mm)
  g.name = name if name
  g
end

def rounded_rect_area_mm2(w, d, r, segs)
  w * d - 4.0 * r * r + 2.0 * segs * r * r * Math.sin(Math::PI / (2.0 * segs))
end

def removed_corner_area_mm2(r, segs)
  r * r - 0.5 * segs * r * r * Math.sin((Math::PI / 2.0) / segs)
end

def volume_mm3_matches?(entity, expected_mm3, rel_tol = 0.002)
  actual = entity.volume * (25.4**3)
  (actual - expected_mm3).abs <= expected_mm3.abs * rel_tol
end

def bounds_mm(entity)
  b = entity.bounds
  [b.min.to_a.map(&:to_mm), b.max.to_a.map(&:to_mm)]
end

def bounds_close?(b1, b2, tol_mm = 0.01)
  2.times do |i|
    3.times do |j|
      return false if (b1[i][j] - b2[i][j]).abs > tol_mm
    end
  end
  true
end

def board_data(entity)
  mod = StudioTools::BoardRoundCorner
  if entity.is_a?(Sketchup::Face)
    mod::Extractor.extract_face(entity)
  else
    mod::Extractor.extract_instance(entity)
  end
end

# 找到离给定三维点（毫米，板件局部坐标）最近的尖角，返回 items 下标。
def corner_index_near(entity, target_mm)
  mod = StudioTools::BoardRoundCorner
  data = board_data(entity)
  target = Geom::Point3d.new(*target_mm.map(&:mm))
  best_i = nil
  best_d = nil
  data.items.each_with_index do |item, i|
    next unless item.type == :corner
    p3 = mod::Builder.to3d(data.origin, data.u_axis, data.v_axis, item.point)
    d = p3.distance(target).to_f
    if best_d.nil? || d < best_d
      best_d = d
      best_i = i
    end
  end
  best_i
end

def find_vertical_edge(entity, top_point, normal, thickness)
  bottom_point = top_point.offset(normal, -thickness)
  tol = 0.001.mm.to_f
  entity.entities.grep(Sketchup::Edge).find do |e|
    a = e.start.position
    b = e.end.position
    (a.distance(top_point).to_f < tol && b.distance(bottom_point).to_f < tol) ||
      (a.distance(bottom_point).to_f < tol && b.distance(top_point).to_f < tol)
  end
end

# 读 PNG 文件头里的宽高（不依赖任何库）。
def png_size(path)
  head = File.binread(path, 24)
  raise "not a PNG: #{path}" unless head && head[1, 3] == 'PNG'
  head[16, 8].unpack('NN')
end

def cap_faces(entity)
  faces = entity.entities.grep(Sketchup::Face)
  caps = faces.select { |f| f.normal.z.abs > 0.999 }
  [faces, caps]
end

tlog "script loaded #{Time.now}"
UI.start_timer(5.0, false) do
  model = nil
  failures = []
  passes = 0
  begin
    load File.join(WORKSPACE, 'board_round_corner.rb')
    M = StudioTools::BoardRoundCorner
    model = Sketchup.active_model
    tlog "plugin loaded, version=#{M::VERSION}, SketchUp=#{Sketchup.version}"

    # 让每个 test 独立：清空模型 -> 建测试对象 -> 调 Core.process -> 断言
    tests = []

    tests << ['扩展注册与菜单命令', lambda {
      names = Sketchup.extensions.map(&:name) rescue []
      assert(names.include?('板件圆角倒角'), "extension 未注册: #{names.inspect}")
      assert(M.respond_to?(:run), 'run 方法未定义')
      assert(M.respond_to?(:run_single), 'run_single 方法未定义')
      assert(M.const_defined?(:CornerPickTool), 'CornerPickTool 未定义')
      assert(M.last_radius_mm.is_a?(Numeric) && M.last_segments.is_a?(Integer), 'last inputs accessor')
      assert(M.parse_radius_mm('20') == 20.0, 'parse 20')
      assert(M.parse_radius_mm('20.5mm') == 20.5, 'parse 20.5mm')
      assert(M.parse_radius_mm('20 MM') == 20.0, 'parse 20 MM')
      assert(M.parse_radius_mm('0').nil?, 'parse 0 should reject')
      assert(M.parse_radius_mm('-5').nil?, 'parse -5 should reject')
      assert(M.parse_radius_mm('abc').nil?, 'parse abc should reject')
      assert(M.parse_radius_mm('20cm').nil?, 'parse 20cm should reject')
      assert(M.parse_segments('8') == 8, 'segments 8')
      assert(M.parse_segments('2') == 2, 'segments 2')
      assert(M.parse_segments('64') == 64, 'segments 64')
      assert(M.parse_segments('1').nil?, 'segments 1 should reject')
      assert(M.parse_segments('65').nil?, 'segments 65 should reject')
      assert(M.parse_segments('8.5').nil?, 'segments 8.5 should reject')
    }]

    tests << ['矩形群组（批量）：圆角/圆弧/厚度/材质/位置/圆弧边可见', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: 'T1-层板')
      top_mat = model.materials.add('TopMat'); top_mat.color = Sketchup::Color.new(200, 30, 30)
      bot_mat = model.materials.add('BotMat'); bot_mat.color = Sketchup::Color.new(30, 200, 30)
      side_mat = model.materials.add('SideMat'); side_mat.color = Sketchup::Color.new(30, 30, 200)
      faces = g.entities.grep(Sketchup::Face)
      top = faces.find { |f| f.normal.z > 0.9 }
      bottom = faces.find { |f| f.normal.z < -0.9 }
      sides = faces - [top, bottom]
      top.material = top_mat
      bottom.material = bot_mat
      sides.each { |s| s.material = side_mat }
      before_bounds = bounds_mm(g)
      before_vol = g.volume * (25.4**3)

      res = M::Core.process(model, [g], radius_mm: 30, segments: 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.skipped.empty?, "skipped=#{res.skipped.inspect}")
      assert(res.processed[0][:filleted] == 4, "filleted=#{res.processed[0][:filleted]}")
      assert(g.valid?, 'group invalid after process')
      assert(g.manifold?, 'rounded group is not manifold')
      assert(g.name == 'T1-层板', "name lost: #{g.name.inspect}")
      assert(g.entities.grep(Sketchup::Face).size == 38, "faces=#{g.entities.grep(Sketchup::Face).size}, expected 38")
      assert(bounds_close?(before_bounds, bounds_mm(g)), "bounds changed: #{before_bounds.inspect} -> #{bounds_mm(g).inspect}")

      expected_vol = rounded_rect_area_mm2(600, 400, 30, 8) * 18
      assert(volume_mm3_matches?(g, expected_vol), "volume mismatch actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      assert((g.volume * 25.4**3) < before_vol, 'volume should decrease after rounding')

      edges = g.entities.grep(Sketchup::Edge)
      arc_edges = edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }
      assert(arc_edges.size == 64, "arc edges=#{arc_edges.size}, expected 64 (4 corners x 8 segs x 2 caps)")
      curves = arc_edges.map(&:curve).uniq
      assert(curves.size == 8, "arc curves=#{curves.size}, expected 8")
      assert(curves.all? { |c| c.edges.size == 8 }, "each arc curve should have 8 edges: #{curves.map { |c| c.edges.size }.inspect}")
      # 圆弧轮廓线必须可见：不柔和（不隐藏）、不平滑、未隐藏
      assert(arc_edges.all? { |e| !e.soft? && !e.smooth? && !e.hidden? }, 'cap arc edges should be visible: not soft, not smooth, not hidden')

      new_faces = g.entities.grep(Sketchup::Face)
      new_caps = new_faces.select { |f| f.normal.z.abs > 0.999 }
      new_sides = new_faces - new_caps
      assert(new_caps.size == 2 && new_sides.size == 36, "caps=#{new_caps.size} sides=#{new_sides.size}")
      top_cap = new_caps.find { |f| f.normal.z > 0.9 }
      bot_cap = new_caps.find { |f| f.normal.z < -0.9 }
      assert(top_cap != bot_cap && top_cap.loops.size == 1 && bot_cap.loops.size == 1, 'top/bottom caps should be two independent single-loop faces')
      top_curves = top_cap.edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }.map(&:curve).uniq
      bot_curves = bot_cap.edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }.map(&:curve).uniq
      assert(top_curves.size == 4 && bot_curves.size == 4, "top/bottom arc curves=#{top_curves.size}/#{bot_curves.size}")
      assert((top_curves & bot_curves).empty?, 'top and bottom arcs must be independent curves')
      assert(top_cap.material == top_mat, "top material=#{top_cap.material.inspect}")
      assert(bot_cap.material == bot_mat, "bottom material=#{bot_cap.material.inspect}")
      assert(new_sides.all? { |f| f.material == side_mat }, 'side materials not preserved')
      curved_sides = new_sides.select { |f| f.edges.any? { |e| e.curve.is_a?(Sketchup::ArcCurve) } }
      assert(curved_sides.size == 32, "curved side quads=#{curved_sides.size}, expected 32")
      vertical_smooth = edges.select { |e| e.soft? && e.smooth? }
      assert(vertical_smooth.size == 4 * (8 + 1), "smooth vertical edges=#{vertical_smooth.size}, expected 36")
      assert(vertical_smooth.all? { |e| d = e.end.position - e.start.position; d.dot(Z_AXIS).abs >= d.length * 0.999 }, 'only vertical arc edges should be smooth')
      zs = new_caps.map { |f| f.vertices.first.position.z.to_mm }.sort
      assert_in_delta(18.0, zs[1] - zs[0], 0.001, 'thickness')
      tlog "  detail: volume_mm3=#{(g.volume * 25.4**3).round(2)} expected=#{expected_vol.round(2)}"
    }]

    tests << ['旋转+平移的群组（批量）：保留变换矩阵', lambda {
      clear_model(model)
      g = build_board_group(model, 500, 300, 18, name: 'T2-旋转板')
      tr = Geom::Transformation.translation([120.mm, -80.mm, 45.mm]) *
           Geom::Transformation.rotation(ORIGIN, Geom::Vector3d.new(0.3, 0.2, 1.0).normalize, 35.degrees)
      g.transform!(tr)
      before_bounds = bounds_mm(g)
      before_vol = g.volume * (25.4**3)
      res = M::Core.process(model, [g], radius_mm: 25, segments: 12)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(g.manifold?, 'rotated group not manifold')
      assert(bounds_close?(before_bounds, bounds_mm(g), 0.02), "rotated bounds changed: #{before_bounds.inspect} -> #{bounds_mm(g).inspect}")
      expected_vol = rounded_rect_area_mm2(500, 300, 25, 12) * 18
      assert(volume_mm3_matches?(g, expected_vol), "rotated volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      assert((g.volume * 25.4**3) < before_vol, 'rotated volume should decrease')
      arcs = g.entities.grep(Sketchup::Edge).select { |e| e.curve.is_a?(Sketchup::ArcCurve) }
      assert(arcs.size == 4 * 12 * 2, "rotated arc edges=#{arcs.size}")
      tlog "  detail: bounds=#{bounds_mm(g).inspect}"
    }]

    tests << ['共用组件（批量）：确认后仅当前实例独立并倒角', lambda {
      clear_model(model)
      defn = model.definitions.add('SharedBoard')
      f = defn.entities.add_face([0, 0, 0], [450.mm, 0, 0], [450.mm, 350.mm, 0], [0, 350.mm, 0])
      f.pushpull(18.mm)
      ci1 = model.entities.add_instance(defn, Geom::Transformation.translation([0, 0, 0]))
      ci2 = model.entities.add_instance(defn, Geom::Transformation.translation([600.mm, 0, 0]))
      assert(defn.instances.size == 2, 'setup: defn should have 2 instances')
      before_bounds = bounds_mm(ci1)
      other_bounds = bounds_mm(ci2)
      other_vol = ci2.volume * (25.4**3)
      asked = nil
      res = M::Core.process(model, [ci1], radius_mm: 20, segments: 10,
                             unique_choice: ->(entity, count) { asked = [entity == ci1, count]; true })
      assert(asked == [true, 2], "unique_choice callback=#{asked.inspect}")
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(ci1.definition != ci2.definition, 'ci1 definition should be unique')
      assert(ci1.definition.instances.size == 1, "ci1 def instances=#{ci1.definition.instances.size}")
      assert(ci2.definition.instances.size == 1, "ci2 def instances=#{ci2.definition.instances.size}")
      assert(ci1.manifold?, 'ci1 not manifold')
      assert(ci2.manifold?, 'ci2 not manifold')
      expected_vol = rounded_rect_area_mm2(450, 350, 20, 10) * 18
      assert(volume_mm3_matches?(ci1, expected_vol), "ci1 volume actual=#{ci1.volume * 25.4**3} expected=#{expected_vol}")
      assert(bounds_close?(before_bounds, bounds_mm(ci1), 0.01), 'ci1 bounds changed')
      assert_in_delta(other_vol, ci2.volume * (25.4**3), other_vol * 0.001, 'ci2 volume changed (should stay rectangular)')
      assert(bounds_close?(other_bounds, bounds_mm(ci2), 0.01), 'ci2 bounds changed')
      assert(ci2.definition.entities.grep(Sketchup::Face).size == 6, "ci2 should still be a 6-face box, got #{ci2.definition.entities.grep(Sketchup::Face).size}")
      tlog "  detail: ci1 volume=#{(ci1.volume * 25.4**3).round(2)} ci2 volume=#{(ci2.volume * 25.4**3).round(2)}"
    }]

    tests << ['共用组件：拒绝独立时安全跳过', lambda {
      clear_model(model)
      defn = model.definitions.add('SharedBoard2')
      f = defn.entities.add_face([0, 0, 0], [400.mm, 0, 0], [400.mm, 300.mm, 0], [0, 300.mm, 0])
      f.pushpull(18.mm)
      ci1 = model.entities.add_instance(defn, Geom::Transformation.translation([0, 0, 0]))
      ci2 = model.entities.add_instance(defn, Geom::Transformation.translation([500.mm, 0, 0]))
      before = ci1.volume * (25.4**3)
      res = M::Core.process(model, [ci1], radius_mm: 20, segments: 8, unique_choice: ->(_e, _n) { false })
      assert(res.processed.empty?, "should process nothing: #{res.processed.inspect}")
      assert(res.skipped.size == 1 && res.skipped[0][:reason].include?('共用'), "skip reason=#{res.skipped.inspect}")
      assert(ci1.definition == ci2.definition, 'definition should remain shared')
      assert(defn.instances.size == 2, 'both instances should remain')
      assert_in_delta(before, ci1.volume * (25.4**3), before * 0.001, 'ci1 volume should be unchanged')
      assert(ci1.definition.entities.grep(Sketchup::Face).size == 6, 'ci1 should still have 6 faces')
    }]

    tests << ['散面（未成组，批量）：新建成组并替换原几何', lambda {
      clear_model(model)
      f = model.entities.add_face([0, 0, 0], [500.mm, 0, 0], [500.mm, 300.mm, 0], [0, 300.mm, 0])
      f.pushpull(18.mm)
      before_faces = model.entities.grep(Sketchup::Face)
      top_face = before_faces.find { |ff| ff.normal.z > 0.9 }
      assert(top_face, 'setup: no top face')
      before_bounds = bounds_mm(model)
      res = M::Core.process(model, [top_face], radius_mm: 30, segments: 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(model.entities.grep(Sketchup::Face).empty?, 'loose faces should be erased')
      assert(model.entities.grep(Sketchup::Edge).empty?, 'loose edges should be erased')
      groups = model.entities.grep(Sketchup::Group)
      assert(groups.size == 1, "groups=#{groups.size}, expected 1")
      g = groups.first
      assert(g.name == '圆角板件', "new group name=#{g.name.inspect}")
      assert(g.manifold?, 'new group not manifold')
      expected_vol = rounded_rect_area_mm2(500, 300, 30, 8) * 18
      assert(volume_mm3_matches?(g, expected_vol), "face-path volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      assert(bounds_close?(before_bounds, bounds_mm(g), 0.01), 'face-path bounds changed')
      assert(g.entities.grep(Sketchup::Face).size == 38, "faces=#{g.entities.grep(Sketchup::Face).size}")
    }]

    tests << ['多选同一散面板件的多个面：只处理一次', lambda {
      clear_model(model)
      f = model.entities.add_face([0, 0, 0], [500.mm, 0, 0], [500.mm, 300.mm, 0], [0, 300.mm, 0])
      f.pushpull(18.mm)
      faces = model.entities.grep(Sketchup::Face)
      res = M::Core.process(model, faces, radius_mm: 25, segments: 8)
      assert(res.processed.size == 1, "processed=#{res.processed.size}, skipped=#{res.skipped.inspect}")
      assert(res.skipped.size == faces.size - 1, "duplicate faces should be skipped: #{res.skipped.inspect}")
      assert(model.entities.grep(Sketchup::Group).size == 1, 'only one new group expected')
    }]

    tests << ['L 形凹多边形（批量）：只倒凸角，保留凹角', lambda {
      clear_model(model)
      g = model.entities.add_group
      pts = [[0, 0, 0], [600.mm, 0, 0], [600.mm, 200.mm, 0], [300.mm, 200.mm, 0], [300.mm, 400.mm, 0], [0, 400.mm, 0]]
      f = g.entities.add_face(pts)
      f.pushpull(18.mm)
      before_bounds = bounds_mm(g)
      res = M::Core.process(model, [g], radius_mm: 20, segments: 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.processed[0][:convex] == 5 && res.processed[0][:concave] == 1, "convex/concave=#{res.processed[0].inspect}")
      assert(res.processed[0][:filleted] == 5, "filleted=#{res.processed[0][:filleted]}")
      assert(g.manifold?, 'L-shape not manifold')
      assert(bounds_close?(before_bounds, bounds_mm(g), 0.01), 'L-shape bounds changed')
      expected_area = 600.0 * 200.0 + 300.0 * 200.0 - 5.0 * (20.0**2 - 0.5 * 20.0**2 * 8 * Math.sin(Math::PI / 16.0))
      expected_vol = expected_area * 18.0
      assert(volume_mm3_matches?(g, expected_vol), "L-shape volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      faces = g.entities.grep(Sketchup::Face)
      assert(faces.size == 48, "L-shape faces=#{faces.size}, expected 48 (6 lines + 5*8 arcs + 2 caps)")
      # 凹角附近应保留非平滑的竖直边
      sharp_edges = g.entities.grep(Sketchup::Edge).reject { |e| e.soft? && e.smooth? }
      assert(sharp_edges.size >= 3, "expected sharp edges at concave corner, got #{sharp_edges.size}")
    }]

    tests << ['半径超限（批量）：拦截且不改模型', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: 'TooBig')
      before_vol = g.volume * (25.4**3)
      res = M::Core.process(model, [g], radius_mm: 200, segments: 8) # 400/2 = 200 -> 必须拦截
      assert(res.processed.empty?, "should not process: #{res.processed.inspect}")
      assert(res.skipped.size == 1, "skipped=#{res.skipped.inspect}")
      reason = res.skipped[0][:reason]
      assert(reason.include?('过大') && reason.include?('一半'), "reason=#{reason}")
      assert(g.entities.grep(Sketchup::Face).size == 6, 'board should remain 6 faces')
      assert_in_delta(before_vol, g.volume * (25.4**3), before_vol * 0.001, 'board volume should be unchanged')
      # 刚好小于一半：应成功
      res2 = M::Core.process(model, [g], radius_mm: 199.9, segments: 6)
      assert(res2.processed.size == 1, "199.9mm should succeed: #{res2.skipped.inspect}")
      assert(g.manifold?, '199.9mm result not manifold')
    }]

    tests << ['非板件/嵌套/边/全部已圆角：友好跳过', lambda {
      clear_model(model)
      # 1) 单面（没有厚度）
      flat = model.entities.add_group
      flat.entities.add_face([0, 0, 0], [100.mm, 0, 0], [100.mm, 100.mm, 0], [0, 100.mm, 0])
      # 2) 嵌套群组：外层群组里再放一块板件
      outer = model.entities.add_group
      ig = outer.entities.add_group
      iff = ig.entities.add_face([0, 0, 0], [300.mm, 0, 0], [300.mm, 200.mm, 0], [0, 200.mm, 0])
      iff.pushpull(18.mm)
      # 3) 一条散边
      edge = model.entities.add_line([0, 0, 0], [100.mm, 0, 0])
      # 4) 已经完全圆角的板件（四个角都是圆弧）
      rounded = build_board_group(model, 400, 300, 18, name: 'AlreadyRounded')
      r1 = M::Core.process(model, [rounded], radius_mm: 20, segments: 8)
      assert(r1.processed.size == 1, 'setup rounding failed')
      assert(rounded.entities.grep(Sketchup::Face).size == 38, 'setup rounded faces')

      res = M::Core.process(model, [flat, outer, edge, rounded], radius_mm: 10, segments: 8)
      assert(res.processed.empty?, "should process nothing: #{res.processed.inspect}")
      assert(res.skipped.size == 4, "skipped=#{res.skipped.inspect}")
      reasons = res.skipped.map { |s| s[:reason] }.join(' | ')
      assert(reasons.include?('底面'), "flat reason missing: #{reasons}")
      assert(reasons.include?('嵌套'), "nested reason missing: #{reasons}")
      assert(reasons.include?('不是群组'), "edge reason missing: #{reasons}")
      assert(reasons.include?('没有可倒角的尖角'), "fully-rounded reason missing: #{reasons}")
      assert(outer.entities.grep(Sketchup::Group).size == 1, 'nested inner group should be untouched')
      assert(rounded.entities.grep(Sketchup::Face).size == 38, 'fully-rounded board should be unchanged')
    }]

    tests << ['局部平面内旋转 30° 的矩形（批量）：任意起始角圆弧', lambda {
      clear_model(model)
      g = build_board_group(model, 500, 300, 18, name: 'T12-平面旋转')
      rot = Geom::Transformation.rotation(ORIGIN, Z_AXIS, 30.degrees)
      g.entities.transform_entities(rot, g.entities.to_a)
      res = M::Core.process(model, [g], radius_mm: 25, segments: 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(g.manifold?, 'in-plane rotated board not manifold')
      expected_vol = rounded_rect_area_mm2(500, 300, 25, 8) * 18
      assert(volume_mm3_matches?(g, expected_vol), "in-plane rotated volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      arcs = g.entities.grep(Sketchup::Edge).select { |e| e.curve.is_a?(Sketchup::ArcCurve) }
      assert(arcs.size == 4 * 8 * 2, "in-plane rotated arc edges=#{arcs.size}")
      assert(g.entities.grep(Sketchup::Face).size == 38, "in-plane rotated faces=#{g.entities.grep(Sketchup::Face).size}")
    }]

    tests << ['直角三角形（含锐角，批量）：切线长大于半径仍能闭合', lambda {
      clear_model(model)
      g = model.entities.add_group
      f = g.entities.add_face([0, 0, 0], [300.mm, 0, 0], [0, 400.mm, 0])
      f.pushpull(18.mm)
      res = M::Core.process(model, [g], radius_mm: 20, segments: 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(g.manifold?, 'triangle board not manifold')
      cut = lambda do |theta|
        t = 20.0 / Math.tan(theta / 2.0)
        sweep = Math::PI - theta
        tri = 0.5 * t * t * Math.sin(theta)
        sector_poly = 0.5 * 8 * 20.0**2 * Math.sin(sweep / 8.0)
        tri_center = 0.5 * 20.0**2 * Math.sin(sweep)
        tri - (sector_poly - tri_center)
      end
      area = 0.5 * 300.0 * 400.0 - cut.call(Math::PI / 2.0) - cut.call(Math.atan2(400.0, 300.0)) - cut.call(Math.atan2(300.0, 400.0))
      expected_vol = area * 18.0
      assert(volume_mm3_matches?(g, expected_vol), "triangle volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      faces = g.entities.grep(Sketchup::Face)
      assert(faces.size == 29, "triangle faces=#{faces.size}, expected 29 (3 lines + 3*8 arcs + 2 caps)")
    }]

    tests << ['激活图层不是 Untagged 时：组内新几何仍为 Untagged', lambda {
      clear_model(model)
      tag = model.layers.add('测试家具层')
      model.active_layer = tag
      begin
        g = build_board_group(model, 400, 300, 18, name: 'T14-图层')
        group_layer_before = g.layer
        res = M::Core.process(model, [g], radius_mm: 20, segments: 8)
        assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
        assert(g.layer == group_layer_before, 'group layer should not change')
        untagged = model.layers[0]
        bad_faces = g.entities.grep(Sketchup::Face).reject { |f| f.layer == untagged }
        bad_edges = g.entities.grep(Sketchup::Edge).reject { |e| e.layer == untagged }
        assert(bad_faces.empty?, "faces not untagged: #{bad_faces.map { |f| f.layer.name }.uniq.inspect}")
        assert(bad_edges.empty?, "edges not untagged: #{bad_edges.map { |e| e.layer.name }.uniq.inspect}")
      ensure
        model.active_layer = model.layers[0]
      end
    }]

    tests << ['单角圆角（群组）：只倒选中角，其余角不变，圆弧轮廓可见，上下端面独立', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: '单角板')
      before_bounds = bounds_mm(g)
      before_vol = g.volume * (25.4**3)
      idx = corner_index_near(g, [0, 0, 0])
      assert(idx, 'setup: corner index not found')

      res = M::Core.process(model, [g], radius_mm: 30, segments: 8, corner_selector: ->(_e, _d) { [idx] })
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.skipped.empty?, "skipped=#{res.skipped.inspect}")
      info = res.processed[0]
      assert(info[:filleted] == 1, "filleted=#{info[:filleted]}")
      assert(info[:corners] == [idx], "corners=#{info[:corners].inspect} expected=[#{idx}]")
      assert(info[:convex] == 4 && info[:concave] == 0, "convex/concave=#{info.inspect}")
      assert(g.valid? && g.manifold?, 'single-corner result invalid/not manifold')

      faces, caps = cap_faces(g)
      assert(faces.size == 14, "faces=#{faces.size}, expected 14 (2 caps + 4 straight + 8 arc)")
      assert(caps.size == 2, "caps=#{caps.size}")
      top_cap = caps.find { |f| f.normal.z > 0.9 }
      bot_cap = caps.find { |f| f.normal.z < -0.9 }
      assert(top_cap != bot_cap, 'top and bottom caps must be distinct faces')
      assert(top_cap.loops.size == 1 && bot_cap.loops.size == 1, 'caps must each be a single face')
      assert(top_cap.valid? && bot_cap.valid?, 'caps must be valid faces')

      top_arc_edges = top_cap.edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }
      bot_arc_edges = bot_cap.edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }
      assert(top_arc_edges.size == 8 && bot_arc_edges.size == 8, "top/bottom arc edges=#{top_arc_edges.size}/#{bot_arc_edges.size}")
      top_curves = top_arc_edges.map(&:curve).uniq
      bot_curves = bot_arc_edges.map(&:curve).uniq
      assert(top_curves.size == 1 && bot_curves.size == 1, "top/bottom arc curves=#{top_curves.size}/#{bot_curves.size}")
      assert(top_curves.first != bot_curves.first, 'top and bottom arcs must not share one curve')
      assert((top_arc_edges + bot_arc_edges).all? { |e| !e.soft? && !e.smooth? && !e.hidden? },
             'single-corner arc outline must be visible (not soft/smooth/hidden)')

      # 顶面轮廓：4 条直线边 + 8 条圆弧边 -> 只有一个角被倒圆
      top_loop = top_cap.outer_loop
      assert(top_loop.edges.size == 12, "top loop edges=#{top_loop.edges.size}")
      assert(top_loop.edges.count { |e| !e.curve } == 4, "top straight edges=#{top_loop.edges.count { |e| !e.curve }}, expected 4")

      # 三个未选中的角必须保持尖角（顶面该点两条边都是直线）
      [[600, 0, 0], [600, 400, 0], [0, 400, 0]].each do |pt_mm|
        pt = Geom::Point3d.new(*pt_mm.map(&:mm))
        vertex = top_cap.vertices.find { |vv| vv.position.distance(pt).to_f < 0.001.mm.to_f }
        verts_mm = top_cap.vertices.map { |vv| vv.position.to_a.map { |x| x.to_mm.round(3) } }
        assert(vertex, "sharp corner vertex missing at #{pt_mm.inspect}; top verts=#{verts_mm.inspect}")
        loop_edges = vertex.edges.select { |e| top_loop.edges.include?(e) }
        assert(loop_edges.size == 2, "corner #{pt_mm.inspect} loop edges=#{loop_edges.size}")
        assert(loop_edges.all? { |e| e.curve.nil? }, "corner #{pt_mm.inspect} should remain sharp (no arc)")
      end

      expected_vol = (600.0 * 400.0 - removed_corner_area_mm2(30.0, 8)) * 18.0
      assert(volume_mm3_matches?(g, expected_vol), "single-corner volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      assert((g.volume * 25.4**3) < before_vol, 'volume should decrease')
      assert(bounds_close?(before_bounds, bounds_mm(g), 0.01), 'bounds changed')

      smooth_edges = g.entities.grep(Sketchup::Edge).select { |e| e.soft? && e.smooth? }
      assert(smooth_edges.size == 8 + 1, "smooth vertical edges=#{smooth_edges.size}, expected 9")
      assert(smooth_edges.all? { |e| d = e.end.position - e.start.position; d.dot(Z_AXIS).abs >= d.length * 0.999 }, 'only vertical edges should be soft+smooth')
      tlog "  detail: volume=#{(g.volume * 25.4**3).round(2)} expected=#{expected_vol.round(2)}"
    }]

    tests << ['连续单角：依次倒两个角，已有圆弧保留，半径可不同', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: '连续单角')
      idx_a = corner_index_near(g, [0, 0, 0])
      res1 = M::Core.process(model, [g], radius_mm: 30, segments: 8, corner_selector: ->(_e, _d) { [idx_a] })
      assert(res1.processed.size == 1, "first corner failed: #{res1.skipped.inspect}")

      # 记录第一个圆弧圆心（局部坐标，毫米）
      top1 = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      curve_a = top1.edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }.map(&:curve).uniq.first
      center_a_before = curve_a.center.to_a.map(&:to_mm)

      idx_b = corner_index_near(g, [600, 0, 0])
      assert(idx_b, 'second corner index not found')
      res2 = M::Core.process(model, [g], radius_mm: 20, segments: 10, corner_selector: ->(_e, _d) { [idx_b] })
      assert(res2.processed.size == 1, "second corner failed: #{res2.skipped.inspect}")
      assert(res2.processed[0][:filleted] == 1, "second filleted=#{res2.processed[0][:filleted]}")
      assert(g.manifold?, 'two-corner board not manifold')

      top_cap = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      curves = top_cap.edges.select { |e| e.curve.is_a?(Sketchup::ArcCurve) }.map(&:curve).uniq
      assert(curves.size == 2, "top arc curves=#{curves.size}, expected 2 (both corners preserved)")
      radii = curves.map { |c| c.radius.to_mm.round(3) }.sort
      assert_in_delta(20.0, radii[0], 0.001, 'first radius')
      assert_in_delta(30.0, radii[1], 0.001, 'second radius')
      seg_counts = curves.map { |c| c.edges.size }.sort
      assert(seg_counts == [8, 10], "segment counts=#{seg_counts.inspect}, expected [8, 10]")

      curve_a_after = curves.find { |c| (c.radius.to_mm - 30.0).abs < 0.001 }
      assert(curve_a_after, 'radius-30 arc missing after second operation')
      center_a_after = curve_a_after.center.to_a.map(&:to_mm)
      3.times { |k| assert_in_delta(center_a_before[k], center_a_after[k], 0.01, "existing arc center changed on axis #{k}") }

      assert(top_cap.outer_loop.edges.count { |e| !e.curve } == 4, 'straight edges should remain 4')
      faces = g.entities.grep(Sketchup::Face)
      assert(faces.size == 24, "faces=#{faces.size}, expected 24 (2 caps + 4 straight + 8 + 10 arc sides)")
      expected_vol = (600.0 * 400.0 - removed_corner_area_mm2(30.0, 8) - removed_corner_area_mm2(20.0, 10)) * 18.0
      assert(volume_mm3_matches?(g, expected_vol), "two-corner volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      arc_edges = g.entities.grep(Sketchup::Edge).select { |e| e.curve.is_a?(Sketchup::ArcCurve) }
      assert(arc_edges.all? { |e| !e.soft? && !e.smooth? && !e.hidden? }, 'all arc outlines should stay visible')
      assert(arc_edges.size == (8 + 10) * 2, "arc edges=#{arc_edges.size}")
    }]

    tests << ['单角半径超限：拦截且不改模型', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: 'SingleTooBig')
      idx = corner_index_near(g, [0, 0, 0])
      before_vol = g.volume * (25.4**3)
      res = M::Core.process(model, [g], radius_mm: 200, segments: 8, corner_selector: ->(_e, _d) { [idx] })
      assert(res.processed.empty?, "should not process: #{res.processed.inspect}")
      assert(res.skipped.size == 1, "skipped=#{res.skipped.inspect}")
      assert(res.skipped[0][:reason].include?('过大'), "reason=#{res.skipped[0][:reason]}")
      assert(g.entities.grep(Sketchup::Face).size == 6, 'board should remain 6 faces')
      assert_in_delta(before_vol, g.volume * (25.4**3), before_vol * 0.001, 'board volume should be unchanged')
    }]

    tests << ['单角选到凹角：友好跳过且不改模型', lambda {
      clear_model(model)
      g = model.entities.add_group
      pts = [[0, 0, 0], [600.mm, 0, 0], [600.mm, 200.mm, 0], [300.mm, 200.mm, 0], [300.mm, 400.mm, 0], [0, 400.mm, 0]]
      f = g.entities.add_face(pts)
      f.pushpull(18.mm)
      idx = corner_index_near(g, [300, 200, 0])
      assert(idx, 'concave corner index not found')
      res = M::Core.process(model, [g], radius_mm: 20, segments: 8, corner_selector: ->(_e, _d) { [idx] })
      assert(res.processed.empty?, "should not process concave corner: #{res.processed.inspect}")
      assert(res.skipped.size == 1 && res.skipped[0][:reason].include?('凹角'), "skip reason=#{res.skipped.inspect}")
      assert(g.entities.grep(Sketchup::Face).size == 8, 'L-shape should remain 8 faces')
    }]

    tests << ['单角圆角（共用组件）：确认独立后只倒当前实例一个角', lambda {
      clear_model(model)
      defn = model.definitions.add('SharedSingle')
      f = defn.entities.add_face([0, 0, 0], [450.mm, 0, 0], [450.mm, 350.mm, 0], [0, 350.mm, 0])
      f.pushpull(18.mm)
      ci1 = model.entities.add_instance(defn, Geom::Transformation.translation([0, 0, 0]))
      ci2 = model.entities.add_instance(defn, Geom::Transformation.translation([600.mm, 0, 0]))
      other_vol = ci2.volume * (25.4**3)
      idx = corner_index_near(ci1, [0, 0, 0])
      asked = nil
      res = M::Core.process(
        model, [ci1], radius_mm: 20, segments: 8,
        unique_choice: ->(entity, count) { asked = [entity == ci1, count]; true },
        corner_selector: ->(_e, _d) { [idx] }
      )
      assert(asked == [true, 2], "unique_choice callback=#{asked.inspect}")
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.processed[0][:filleted] == 1, "filleted=#{res.processed[0][:filleted]}")
      assert(ci1.definition != ci2.definition, 'ci1 definition should be unique')
      assert(ci1.manifold? && ci2.manifold?, 'instances should stay manifold')
      expected_vol = (450.0 * 350.0 - removed_corner_area_mm2(20.0, 8)) * 18.0
      assert(volume_mm3_matches?(ci1, expected_vol), "ci1 volume actual=#{ci1.volume * 25.4**3} expected=#{expected_vol}")
      assert_in_delta(other_vol, ci2.volume * (25.4**3), other_vol * 0.001, 'ci2 volume should stay unchanged')
      assert(ci2.definition.entities.grep(Sketchup::Face).size == 6, 'ci2 should still be a 6-face box')
    }]

    tests << ['单角圆角（散面）：只倒一个角并成组', lambda {
      clear_model(model)
      f = model.entities.add_face([0, 0, 0], [500.mm, 0, 0], [500.mm, 300.mm, 0], [0, 300.mm, 0])
      f.pushpull(18.mm)
      top = model.entities.grep(Sketchup::Face).find { |ff| ff.normal.z > 0.9 }
      assert(top, 'setup: no top face')
      idx = corner_index_near(top, [0, 0, 0])
      before_bounds = bounds_mm(model)
      res = M::Core.process(model, [top], radius_mm: 30, segments: 8, corner_selector: ->(_e, _d) { [idx] })
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.processed[0][:filleted] == 1, "filleted=#{res.processed[0][:filleted]}")
      assert(model.entities.grep(Sketchup::Face).empty?, 'loose faces should be erased')
      groups = model.entities.grep(Sketchup::Group)
      assert(groups.size == 1, "groups=#{groups.size}")
      g = groups.first
      assert(g.name == '圆角板件' && g.manifold?, 'new group invalid')
      assert(g.entities.grep(Sketchup::Face).size == 14, "faces=#{g.entities.grep(Sketchup::Face).size}")
      expected_vol = (500.0 * 300.0 - removed_corner_area_mm2(30.0, 8)) * 18.0
      assert(volume_mm3_matches?(g, expected_vol), "face-path volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")
      assert(bounds_close?(before_bounds, bounds_mm(g), 0.01), 'bounds changed')
    }]

    tests << ['单角撤销：一次 Ctrl+Z 还原', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: 'UndoSingle')
      idx = corner_index_near(g, [0, 0, 0])
      before_vol = g.volume * (25.4**3)
      res = M::Core.process(model, [g], radius_mm: 30, segments: 8, corner_selector: ->(_e, _d) { [idx] })
      assert(res.processed.size == 1, 'setup failed')
      Sketchup.undo
      g2 = model.entities.grep(Sketchup::Group).find { |x| x.name == 'UndoSingle' }
      assert(g2, 'group missing after undo')
      assert(g2.entities.grep(Sketchup::Face).size == 6, "faces after undo=#{g2.entities.grep(Sketchup::Face).size}")
      assert_in_delta(before_vol, g2.volume * (25.4**3), before_vol * 0.001, 'volume after undo')
    }]

    tests << ['选中竖直角色边反推角：编辑群组内 / 顶层散面', lambda {
      clear_model(model)
      # A) 群组编辑状态
      g = build_board_group(model, 600, 400, 18, name: 'EdgePick')
      model.active_path = [g]
      begin
        data = board_data(g)
        idx = corner_index_near(g, [0, 0, 0])
        top_point = M::Builder.to3d(data.origin, data.u_axis, data.v_axis, data.items[idx].point)
        edge = find_vertical_edge(g, top_point, data.normal, data.thickness)
        unless edge
          ends = g.entities.grep(Sketchup::Edge).map { |e| [e.start.position.to_a.map { |x| x.to_mm.round(3) }, e.end.position.to_a.map { |x| x.to_mm.round(3) }] }
          raise "setup: vertical corner edge not found; top=#{top_point.to_a.map { |x| x.to_mm.round(3) }.inspect} bottom=#{top_point.offset(data.normal, -data.thickness).to_a.map { |x| x.to_mm.round(3) }.inspect} idx=#{idx.inspect} edges=#{ends.inspect}"
        end
        info = M::Core.corner_from_edges(model, model.active_path, [edge])
        assert(info[:entity] == g, "entity=#{info[:entity].inspect}")
        assert(info[:index] == idx, "index=#{info[:index]} expected=#{idx}")

        res = M::Core.process(model, [info[:entity]], radius_mm: 25, segments: 8,
                              corner_selector: ->(_e, _d) { [info[:index]] })
        assert(res.processed.size == 1, "edit-context rounding: #{res.processed.inspect} #{res.skipped.inspect}")
        assert(g.manifold?, 'edit-context rounding result not manifold')
        assert(g.entities.grep(Sketchup::Face).size == 14, "faces=#{g.entities.grep(Sketchup::Face).size}")

        # 选中水平边（不是竖直角色边）应给出友好错误
        top_loop = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }.outer_loop
        straight_edge = top_loop.edges.find { |e| e.curve.nil? }
        begin
          M::Core.corner_from_edges(model, model.active_path, [straight_edge])
          raise 'ASSERT FAILED: straight edge should not map to a corner'
        rescue StudioTools::BoardRoundCorner::BoardError => e
          assert(e.message.include?('不是板件的竖直角色边'), "unexpected error: #{e.message}")
        end
      ensure
        model.active_path = nil
      end

      # B) 顶层散面
      clear_model(model)
      f = model.entities.add_face([0, 0, 0], [500.mm, 0, 0], [500.mm, 300.mm, 0], [0, 300.mm, 0])
      f.pushpull(18.mm)
      loose_face = model.entities.grep(Sketchup::Face).find { |ff| ff.normal.z > 0.9 }
      data2 = board_data(loose_face)
      idx2 = corner_index_near(loose_face, [0, 0, 0])
      top_point2 = M::Builder.to3d(data2.origin, data2.u_axis, data2.v_axis, data2.items[idx2].point)
      bottom_point2 = top_point2.offset(data2.normal, -data2.thickness)
      edge2 = model.entities.grep(Sketchup::Edge).find do |e|
        a = e.start.position; b = e.end.position
        tol = 0.001.mm.to_f
        (a.distance(top_point2).to_f < tol && b.distance(bottom_point2).to_f < tol) ||
          (a.distance(bottom_point2).to_f < tol && b.distance(top_point2).to_f < tol)
      end
      assert(edge2, 'setup: loose vertical corner edge not found')
      info2 = M::Core.corner_from_edges(model, nil, [edge2])
      assert(info2[:entity].is_a?(Sketchup::Face), "loose entity=#{info2[:entity].inspect}")
      assert(info2[:index] == idx2, "loose index=#{info2[:index]} expected=#{idx2}")
    }]

    tests << ['点击选角工具：选中板件后每个角都有标记 / 悬停 / 只倒该角 / 剩余角继续可选', lambda {
      clear_model(model)
      g = build_board_group(model, 600, 400, 18, name: 'ToolBoard')
      view = model.active_view
      view.camera = Sketchup::Camera.new(
        Geom::Point3d.new(900.mm, -600.mm, 800.mm),
        Geom::Point3d.new(300.mm, 200.mm, 9.mm),
        Z_AXIS, true
      )
      view.refresh

      # 1) 构造工具后立刻给每个尖角生成标记（不需要鼠标悬停）
      tool = M::CornerPickTool.new([g])
      assert(tool.markers.size == 4, "markers=#{tool.markers.size} expected 4")
      assert(tool.markers.all?(&:convex), 'rect corners should all be convex')
      assert(tool.hover.nil?, 'hover should be nil before mouse move')
      # 没有 hover 时 draw 也必须能画出所有标记且不报错
      tool.draw(view)
      tool.draw(0, view)

      # 标记在竖直角色边中点：z = -9mm
      m0 = tool.markers.min_by { |m| m.point.distance(Geom::Point3d.new(0, 0, -9.mm)).to_f }
      assert(m0 && m0.point.distance(Geom::Point3d.new(0, 0, -9.mm)).to_f < 0.01.mm.to_f, 'marker should sit at vertical edge midpoint')
      assert(m0.corner_index == corner_index_near(g, [0, 0, 0]), "marker index=#{m0.corner_index}")

      # 2) 鼠标移到标记上 -> hover 命中；移开 -> 不命中
      sp = view.screen_coords(m0.point)
      tool.onMouseMove(0, sp.x.to_i, sp.y.to_i, view)
      assert(tool.hover && tool.hover.key == m0.key, 'hover should hit the marker')
      tool.draw(view)
      sp_mid = view.screen_coords(Geom::Point3d.new(300.mm, 200.mm, -9.mm))
      tool.onMouseMove(0, sp_mid.x.to_i, sp_mid.y.to_i, view)
      assert(tool.hover.nil?, 'hover should be nil in board middle')
      assert(tool.marker_at(view, sp_mid.x, sp_mid.y).nil?, 'marker_at middle should be nil')

      # 3) 执行：只倒 m0 那个角
      res = tool.perform_pick(m0, 30, 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.processed[0][:filleted] == 1, "filleted=#{res.processed[0][:filleted]}")
      assert(g.valid? && g.manifold?, 'tool result invalid/not manifold')
      faces, caps = cap_faces(g)
      assert(faces.size == 14, "tool result faces=#{faces.size}, expected 14")
      assert(caps.size == 2, "caps=#{caps.size}")
      top_cap = caps.find { |f| f.normal.z > 0.9 }
      assert(top_cap.edges.count { |e| e.curve.is_a?(Sketchup::ArcCurve) } == 8, 'tool should round exactly one corner')
      expected_vol = (600.0 * 400.0 - removed_corner_area_mm2(30.0, 8)) * 18.0
      assert(volume_mm3_matches?(g, expected_vol), "tool volume actual=#{g.volume * 25.4**3} expected=#{expected_vol}")

      # 4) 处理完自动重建标记：被倒的角不再有标记，其余 3 个角还在
      assert(tool.markers.size == 3, "after pick markers=#{tool.markers.size} expected 3")
      assert(tool.markers.none? { |m| m.key == m0.key }, 'rounded corner marker should be gone')
      assert(tool.marker_at(view, sp.x, sp.y).nil?, 'rounded corner should not be selectable')
      tool.markers.each do |m|
        s = view.screen_coords(m.point)
        assert(tool.marker_at(view, s.x, s.y).key == m.key, "remaining marker #{m.key.inspect} should be hittable")
      end

      # 5) 再点一个剩下的角：已有圆弧保留，共 2 个圆角
      m1 = tool.markers.find { |m| m.point.distance(Geom::Point3d.new(600.mm, 0, -9.mm)).to_f < 0.01.mm.to_f }
      res2 = tool.perform_pick(m1, 50, 8)
      assert(res2.processed.size == 1 && res2.processed[0][:filleted] == 1, "second pick=#{res2.processed.inspect} #{res2.skipped.inspect}")
      assert(tool.markers.size == 2, "after second pick markers=#{tool.markers.size} expected 2")
      top_cap = g.entities.grep(Sketchup::Face).find { |f| f.normal.z > 0.9 }
      assert(top_cap.edges.count { |e| e.curve.is_a?(Sketchup::ArcCurve) } == 16, 'should keep both rounded corners')
      assert(g.manifold?, 'board should stay manifold after second pick')

      # 6) 工具可以被 select_tool 正常激活/退出
      model.select_tool(tool)
      assert(tool.onCancel(0, view) == false, 'onCancel should return false to deactivate')
      model.select_tool(nil)

      # 7) 预选板件时，其他板件的角不会被标记
      other = build_board_group(model, 300, 200, 18, name: 'OtherBoard')
      other.transform!(Geom::Transformation.translation([800.mm, 0, 0]))
      view.refresh
      tool3 = M::CornerPickTool.new([g])
      assert(tool3.markers.all? { |m| m.entity == g }, 'markers must belong to selected board only')
      assert(tool3.markers.size == 2, "tool3 markers=#{tool3.markers.size}")
    }]

    tests << ['点击选角工具：凹角灰标不可倒 / 散面处理后被新群组接管 / 非板件给出原因', lambda {
      clear_model(model)
      # L 形板件：5 个凸角 + 1 个凹角
      g = model.entities.add_group
      f = g.entities.add_face([0, 0, 0], [400.mm, 0, 0], [400.mm, 200.mm, 0], [200.mm, 200.mm, 0], [200.mm, 400.mm, 0], [0, 400.mm, 0])
      f.pushpull(18.mm)
      view = model.active_view
      view.camera = Sketchup::Camera.new(
        Geom::Point3d.new(900.mm, -600.mm, 800.mm),
        Geom::Point3d.new(200.mm, 200.mm, 9.mm),
        Z_AXIS, true
      )
      view.refresh
      tool = M::CornerPickTool.new([g])
      assert(tool.markers.size == 6, "L markers=#{tool.markers.size} expected 6")
      assert(tool.markers.count(&:convex) == 5, "convex=#{tool.markers.count(&:convex)}")
      concave = tool.markers.find { |m| !m.convex }
      assert(concave, 'concave corner should have a marker')
      assert(concave.corner_index == corner_index_near(g, [200, 200, 0]), "concave index=#{concave.corner_index}")
      sp = view.screen_coords(concave.point)
      tool.onMouseMove(0, sp.x.to_i, sp.y.to_i, view)
      assert(tool.hover && tool.hover.key == concave.key, 'hover concave marker')
      tool.draw(view)
      res = tool.perform_pick(concave, 20, 8) # 绕过界面直接调用也必须是安全跳过
      assert(res.processed.empty? && res.skipped.size == 1, "concave pick should skip: #{res.inspect}")
      assert(tool.markers.size == 6, 'concave skip must keep all markers')

      # 散面：倒一个角后旧面失效，工具要自动换成新群组并继续标出剩余 3 个角
      clear_model(model)
      f2 = model.entities.add_face([0, 0, 0], [600.mm, 0, 0], [600.mm, 400.mm, 0], [0, 400.mm, 0])
      f2.pushpull(18.mm)
      view = model.active_view
      view.camera = Sketchup::Camera.new(
        Geom::Point3d.new(900.mm, -600.mm, 800.mm),
        Geom::Point3d.new(300.mm, 200.mm, 9.mm),
        Z_AXIS, true
      )
      view.refresh
      top_face = model.entities.grep(Sketchup::Face).find { |ff| ff.normal.z > 0.9 }
      tool2 = M::CornerPickTool.new([top_face])
      assert(tool2.markers.size == 4, "face markers=#{tool2.markers.size}")
      fm = tool2.markers.min_by { |m| m.point.distance(Geom::Point3d.new(0, 0, -9.mm)).to_f }
      res2 = tool2.perform_pick(fm, 40, 8)
      assert(res2.processed.size == 1, "face pick skipped: #{res2.skipped.inspect}")
      new_entity = res2.processed[0][:entity]
      assert(new_entity.is_a?(Sketchup::Group) && new_entity.valid?, "result entity=#{new_entity.inspect}")
      assert(!top_face.valid?, 'old loose face should be erased')
      assert(tool2.boards == [new_entity], "boards=#{tool2.boards.inspect}")
      assert(tool2.markers.size == 3, "after face pick markers=#{tool2.markers.size} expected 3")
      assert(tool2.markers.all? { |m| m.entity == new_entity }, 'remaining markers should belong to new group')
      _, caps = cap_faces(new_entity)
      assert(caps.size == 2, "new group caps=#{caps.size}")
      top_cap = caps.find { |ff| ff.normal.z > 0.9 }
      assert(top_cap.edges.count { |e| e.curve.is_a?(Sketchup::ArcCurve) } == 8, 'new group should have one rounded corner')

      # 非板件（只有单面、没有厚度）：没有标记，但要给出原因
      clear_model(model)
      flat = model.entities.add_group
      flat.entities.add_face([0, 0, 0], [400.mm, 0, 0], [400.mm, 300.mm, 0], [0, 300.mm, 0])
      bad = M::CornerPickTool.new([flat])
      assert(bad.markers.empty?, 'single-face group should have no markers')
      assert(!bad.reason.to_s.empty?, 'reason should explain why')
    }]

    tests << ['点击选角工具：点圆环以外（另一块板件/空白处）退出工具并选中点击对象', lambda {
      clear_model(model)
      g1 = build_board_group(model, 600, 400, 18, name: 'Board1')
      g2 = build_board_group(model, 500, 400, 18, name: 'Board2')
      g2.transform!(Geom::Transformation.translation([800.mm, 0, 0]))
      view = model.active_view
      view.camera = Sketchup::Camera.new(
        Geom::Point3d.new(1400.mm, -900.mm, 1300.mm),
        Geom::Point3d.new(700.mm, 200.mm, 0),
        Z_AXIS, true
      )
      view.refresh

      tool = M::CornerPickTool.new([g1])
      assert(tool.markers.size == 4, "markers=#{tool.markers.size}")
      model.select_tool(tool)
      assert(tool.active, 'tool should be active after select_tool')
      assert(tool.markers.all? { |m| m.entity == g1 }, 'markers initially on board 1')

      # 点第二块板件中部（不是圆环）：应退出工具并选中第二块板件
      sp2 = view.screen_coords(Geom::Point3d.new(1050.mm, 200.mm, -9.mm))
      assert(tool.marker_at(view, sp2.x, sp2.y).nil?, 'board2 middle should not hit a marker')
      tool.onLButtonDown(0, sp2.x.to_i, sp2.y.to_i, view)
      assert(!tool.active, 'tool should deactivate after clicking another board')
      assert(model.selection.to_a == [g2], "selection should be board2, got #{model.selection.to_a.inspect}")

      # 用新选区重新启动工具：标记应全部落在第二块板件上
      tool2 = M::CornerPickTool.new(model.selection.to_a)
      assert(tool2.markers.size == 4, "tool2 markers=#{tool2.markers.size}")
      assert(tool2.markers.all? { |m| m.entity == g2 }, 'tool2 markers should be on board 2')
      model.select_tool(tool2)
      assert(tool2.active, 'tool2 active')

      # 点空白处：退出工具并清空选区
      sp_empty = view.screen_coords(Geom::Point3d.new(1800.mm, -900.mm, 0))
      tool2.onLButtonDown(0, sp_empty.x.to_i, sp_empty.y.to_i, view)
      assert(!tool2.active, 'tool2 should deactivate after clicking empty space')
      assert(model.selection.empty?, "selection should be cleared, got #{model.selection.to_a.inspect}")
    }]

    tests << ['点击选角工具：移动/旋转/缩放过的板件，圆环与预览跟随板件（世界坐标）', lambda {
      clear_model(model)
      g1 = build_board_group(model, 600, 400, 18, name: 'Board1')
      g2 = build_board_group(model, 500, 300, 18, name: 'Board2')
      # 平移 + 绕 Z 旋转 25° + 绕 X 倾斜 8°：模拟用户随手摆好的板件
      tr = Geom::Transformation.translation([900.mm, 150.mm, 40.mm]) *
           Geom::Transformation.rotation(ORIGIN, Z_AXIS, 25.degrees) *
           Geom::Transformation.rotation(ORIGIN, X_AXIS, 8.degrees)
      g2.transform!(tr)

      view = model.active_view
      view.camera = Sketchup::Camera.new(
        Geom::Point3d.new(1600.mm, -900.mm, 1500.mm),
        Geom::Point3d.new(900.mm, 250.mm, 0),
        Z_AXIS, true
      )
      view.refresh

      tool = M::CornerPickTool.new([g2])
      assert(tool.markers.size == 4, "markers=#{tool.markers.size}")
      assert(tool.markers.all? { |m| m.entity == g2 }, 'markers should belong to board2')

      # 1) 标记世界坐标 = 局部角点中点经实例 Transformation 换算后的坐标
      data = board_data(g2)
      expected = data.items.each_with_index.filter_map do |item, i|
        next unless item.type == :corner
        top = M::Builder.to3d(data.origin, data.u_axis, data.v_axis, item.point)
        top.offset(data.normal, -data.thickness / 2.0).transform(g2.transformation)
      end
      assert(expected.size == 4, "expected corners=#{expected.size}")
      tool.markers.each do |m|
        nearest = expected.min_by { |e| e.distance(m.point).to_f }
        dist_mm = nearest.distance(m.point).to_f * 25.4
        assert(dist_mm < 0.01, "marker #{m.corner_index} should be at transformed corner, off by #{dist_mm}mm")
      end

      # 2) 标记必须落在第二块板件的世界包围盒里，绝不能落在第一块板件上（旧 bug：停在原局部坐标）
      b2 = g2.bounds
      b1 = g1.bounds
      tool.markers.each do |m|
        assert(b2.contains?(m.point), "marker #{m.corner_index} outside board2 bounds: #{m.point.to_a.map(&:to_mm)}")
        assert(!b1.contains?(m.point), "marker #{m.corner_index} should not be on board1: #{m.point.to_a.map(&:to_mm)}")
      end

      # 3) 命中测试：鼠标放在第二块板件标记的屏幕位置 -> 命中；放在第一块板件对应区域 -> 不命中
      marker = tool.markers.min_by { |m| m.point.distance(expected[0]).to_f }
      sp = view.screen_coords(marker.point)
      assert(tool.marker_at(view, sp.x.to_i, sp.y.to_i).key == marker.key, 'marker should be hittable on board2')
      sp1 = view.screen_coords(Geom::Point3d.new(300.mm, 200.mm, -9.mm))
      assert(tool.marker_at(view, sp1.x.to_i, sp1.y.to_i).nil?, 'board1 area must not hit board2 markers')

      # 4) 悬停 + 预览：圆弧预览点也在第二块板件附近（旧 bug 会画到第一块板件上）
      tool.onMouseMove(0, sp.x.to_i, sp.y.to_i, view)
      assert(tool.hover && tool.hover.key == marker.key, 'hover should hit board2 marker')
      tool.draw(view)
      profile = M::Fillet.compute(data, 30, 8, corners: [marker.corner_index])
      arc_pts = tool.send(:arc_screen_points, view, g2, data, profile.items[marker.corner_index], 0.0)
      assert(arc_pts.size >= 2, 'preview arc should have points')
      c2 = view.screen_coords(Geom::Point3d.new(1063.mm, 392.mm, 40.mm)) # 板2大致中心
      c1 = view.screen_coords(Geom::Point3d.new(300.mm, 200.mm, 0))      # 板1中心
      arc_pts.each do |px, py|
        d2 = Math.hypot(px - c2.x, py - c2.y)
        d1 = Math.hypot(px - c1.x, py - c1.y)
        assert(d2 < d1, "preview point (#{px.round(1)}, #{py.round(1)}) closer to board1 (#{d1.round(1)}) than board2 (#{d2.round(1)})")
      end

      # 5) 在变换过的板件上只倒该角：几何正确、体积正确、剩余标记仍在第二块板件上
      res = tool.perform_pick(marker, 30, 8)
      assert(res.processed.size == 1, "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}")
      assert(res.processed[0][:filleted] == 1, "filleted=#{res.processed[0][:filleted]}")
      assert(g2.valid? && g2.manifold?, 'transformed board should stay manifold')
      expected_vol = (500.0 * 300.0 - removed_corner_area_mm2(30.0, 8)) * 18.0
      assert(volume_mm3_matches?(g2, expected_vol), "volume actual=#{g2.volume * 25.4**3} expected=#{expected_vol}")
      assert(tool.markers.size == 3, "after pick markers=#{tool.markers.size} expected 3")
      b2_after = g2.bounds
      tool.markers.each do |m|
        assert(m.entity == g2, 'remaining markers should still belong to board2')
        assert(b2_after.contains?(m.point), "remaining marker #{m.corner_index} outside transformed board bounds")
        assert(!g1.bounds.contains?(m.point), 'remaining marker should not drift onto board1')
      end
    }]

    tests << ['界面图标与工具栏：两个命令都有 24/32 图标、图标互不重复、tooltip/状态栏文字齐全、工具栏已注册', lambda {
      clear_model(model)
      single = M.instance_variable_get(:@single_command)
      batch = M.instance_variable_get(:@batch_command)
      assert(single.is_a?(UI::Command) && batch.is_a?(UI::Command), 'two commands should be registered')

      expected = [
        ['single_corner', single, '板件单角圆角'],
        ['batch_corner', batch, '板件全部凸角圆角'],
      ]
      blobs = []
      expected.each do |base, cmd, title|
        small = File.join(M::ICONS_DIR, "#{base}_24.png")
        large = File.join(M::ICONS_DIR, "#{base}_32.png")
        assert(File.exist?(small), "missing icon #{small}")
        assert(File.exist?(large), "missing icon #{large}")
        assert(png_size(small) == [24, 24], "#{small} size=#{png_size(small).inspect} expected 24x24")
        assert(png_size(large) == [32, 32], "#{large} size=#{png_size(large).inspect} expected 32x32")

        # 命令上确实挂了图标，且指向存在的文件
        assert(!cmd.small_icon.to_s.empty? && File.exist?(cmd.small_icon), "small_icon not set for #{base}")
        assert(!cmd.large_icon.to_s.empty? && File.exist?(cmd.large_icon), "large_icon not set for #{base}")
        assert(File.basename(cmd.small_icon) == "#{base}_24.png", "small_icon=#{cmd.small_icon}")
        assert(File.basename(cmd.large_icon) == "#{base}_32.png", "large_icon=#{cmd.large_icon}")

        # 仅图标按钮的无障碍标签：tooltip / 状态栏文字 / 菜单文字都不能为空，且说明用途
        assert(cmd.tooltip.to_s.include?(title), "tooltip should mention #{title}: #{cmd.tooltip.inspect}")
        assert(!cmd.status_bar_text.to_s.strip.empty?, "status_bar_text missing for #{base}")
        assert(cmd.menu_text.to_s.include?(title), "menu_text=#{cmd.menu_text.inspect}")

        blobs << File.binread(small)
      end
      assert(blobs[0] != blobs[1], 'two command icons must not be identical')

      # 图标有实际内容（不是全透明空图）
      [File.join(M::ICONS_DIR, 'single_corner_24.png'), File.join(M::ICONS_DIR, 'batch_corner_24.png')].each do |path|
        assert(File.size(path) > 200, "#{path} looks empty")
      end

      toolbar = M.instance_variable_get(:@toolbar)
      assert(!toolbar.nil?, 'toolbar should be registered')
      assert(toolbar.visible?, 'toolbar should be visible after registration')
      if toolbar.respond_to?(:name)
        assert(toolbar.name == 'StudioTools 板件工具', "toolbar name=#{toolbar.name.inspect}")
      end
      if toolbar.respond_to?(:count)
        assert(toolbar.count >= 2, "toolbar should hold 2 buttons, count=#{toolbar.count}")
      end
    }]

    tests.each_with_index do |(name, fn), idx|
      begin
        tlog "TEST #{idx + 1}: #{name}"
        fn.call
        passes += 1
        tlog "  PASS"
      rescue Exception => e
        failures << name
        tlog "  FAIL: #{e.class}: #{e.message}"
        tlog "  #{e.backtrace.first(6).join("\n  ")}"
      end
    end

    tlog "SUMMARY: passes=#{passes}, failures=#{failures.size} #{failures.inspect}"
  rescue Exception => e
    tlog "FATAL: #{e.class}: #{e.message}"
    tlog e.backtrace.first(12).join("\n")
  ensure
    clear_model(model) rescue nil
    model.modified = false rescue nil
    tlog "DONE #{Time.now}"
    Sketchup.quit rescue nil
  end
end
