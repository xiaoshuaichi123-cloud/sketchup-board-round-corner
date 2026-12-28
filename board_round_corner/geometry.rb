# encoding: UTF-8
# frozen_string_literal: true
#
# 几何核心：识别板件 -> 计算圆角切线 -> 重建带圆角的实体。
#
# 设计原则（为什么这么拆）：
#   1. 先“只读”地把板件信息提取出来并算好圆角；只要算不出来就直接跳过，绝不动原模型。
#   2. 所有长度输入用 mm，进入几何计算前统一用 .mm 转成 SketchUp 内部英寸，
#      显示给用户时再用 .to_mm 转回毫米，避免“填 20 结果变成 20 英寸”的缩放事故。
#   3. 重建只在原群组/组件的局部坐标系里做，实例自身的 Transformation 原封不动，
#      所以旋转、移动过的板件倒角后位置不会跑。
#   4. 轮廓统一用“节点序列”（尖角 / 圆弧）描述：这样已经倒过圆角的板件还能继续
#      给另一个角倒圆角，原有圆弧原样保留，未选中的角保持不变。

require 'sketchup.rb'

module StudioTools
  module BoardRoundCorner
    # 长度容差：单位是英寸。1e-4 英寸 ≈ 0.00254 mm，远小于家具板件精度，
    # 又能吸收 SketchUp 浮点计算误差。
    LEN_EPS       = 1.0e-4 unless const_defined?(:LEN_EPS, false)
    ANGLE_EPS     = 1.0e-7 unless const_defined?(:ANGLE_EPS, false)
    MIN_FACE_AREA = (1.0.mm)**2 unless const_defined?(:MIN_FACE_AREA, false)
    MIN_THICKNESS = 0.01.mm unless const_defined?(:MIN_THICKNESS, false)

    # 业务异常：消息直接展示给用户，不打印堆栈。
    unless const_defined?(:BoardError, false)
      class BoardError < StandardError; end
    end

    # 轮廓上的一个节点（二维坐标，单位英寸，位于板件顶面平面内）。
    #   type == :corner -> 尖角，只用 point
    #   type == :arc    -> 圆弧，用 center / radius / start_angle / end_angle / segments
    # 圆弧按逆时针方向从 start_angle 扫到 end_angle（end_angle > start_angle）。
    OutlineItem = Struct.new(
      :type, :point, :center, :radius, :start_angle, :end_angle, :segments,
      keyword_init: true
    ) unless const_defined?(:OutlineItem, false)

    # 整块板件的圆角方案：items 为最终轮廓，filleted 为本次新倒圆的角在 items 中的下标。
    Profile = Struct.new(
      :items, :filleted, :convex_count, :concave_count, :radius, :segments,
      keyword_init: true
    ) unless const_defined?(:Profile, false)

    # 提取出来的板件信息。
    BoardData = Struct.new(
      :kind, :target, :entities, :top_face, :bottom_face,
      :normal, :thickness, :origin, :u_axis, :v_axis,
      :items, :materials, :loose_entities, :layer,
      keyword_init: true
    ) unless const_defined?(:BoardData, false)

    # 二维向量小工具（数组形式，避免频繁创建 Geom 对象）。
    module Vec2
      module_function

      def sub(a, b)
        [a[0] - b[0], a[1] - b[1]]
      end

      def add(a, b)
        [a[0] + b[0], a[1] + b[1]]
      end

      def mul(a, k)
        [a[0] * k, a[1] * k]
      end

      def dot(a, b)
        a[0] * b[0] + a[1] * b[1]
      end

      def cross(a, b)
        a[0] * b[1] - a[1] * b[0]
      end

      def length(a)
        Math.hypot(a[0], a[1])
      end

      def dist2(a, b)
        dx = a[0] - b[0]
        dy = a[1] - b[1]
        dx * dx + dy * dy
      end

      def normalize(a)
        len = length(a)
        raise BoardError, '轮廓存在重合点或零长度边，无法计算圆角' if len <= LEN_EPS
        [a[0] / len, a[1] / len]
      end
    end

    # 轮廓节点的小工具：取节点在环上的入口点 / 出口点。
    # 相邻两个节点之间由一条直线段连接：item[i] 的出口点 -> item[i+1] 的入口点。
    module Outline
      module_function

      def corner(point)
        OutlineItem.new(type: :corner, point: point)
      end

      def arc(center:, radius:, start_angle:, end_angle:, segments:)
        OutlineItem.new(
          type: :arc,
          center: center,
          radius: radius,
          start_angle: start_angle,
          end_angle: end_angle,
          segments: segments
        )
      end

      def entry_point(item)
        return item.point if item.type == :corner
        arc_point(item, item.start_angle)
      end

      def exit_point(item)
        return item.point if item.type == :corner
        arc_point(item, item.end_angle)
      end

      def arc_point(item, angle)
        [
          item.center[0] + item.radius * Math.cos(angle),
          item.center[1] + item.radius * Math.sin(angle)
        ]
      end

      def normalize_angle(angle)
        value = angle % (2.0 * Math::PI)
        value += 2.0 * Math::PI if value < 0.0
        value
      end
    end

    # 把板件里的面/边翻译成“板件信息”。
    module Extractor
      module_function

      # 群组 / 组件实例：只处理它自己定义里的直接几何，不递归子群组。
      def extract_instance(entity)
        unless entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          raise BoardError, '不是群组或组件实例'
        end

        entities =
          if entity.is_a?(Sketchup::Group)
            entity.entities
          else
            entity.definition.entities
          end

        all = entities.to_a
        unsupported = all.reject { |e| e.is_a?(Sketchup::Face) || e.is_a?(Sketchup::Edge) }
        unless unsupported.empty?
          nested = unsupported.any? do |e|
            e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance)
          end
          if nested
            raise BoardError, '内部含有嵌套群组/组件，只支持单一板件，已跳过'
          else
            raise BoardError, '内部含有辅助线、标注或其他非几何对象，为避免重建时丢失，已跳过'
          end
        end

        faces = all.grep(Sketchup::Face)
        extract_from_faces(faces, entities, kind: :instance, target: entity, loose_entities: nil)
      end

      # 散面（未成组）：只在“这块面所在的连通体本身就是一块独立板件”时才处理。
      def extract_face(face)
        unless face.is_a?(Sketchup::Face) && face.valid?
          raise BoardError, '选中的不是有效面'
        end

        entities = parent_entities(face)
        connected = face.all_connected
        faces = connected.grep(Sketchup::Face)
        raise BoardError, '选中的面没有连成一块有厚度的板件' if faces.size < 3

        extract_from_faces(
          faces, entities,
          kind: :face, target: face, loose_entities: connected
        )
      end

      # face.parent 在不同版本/不同上下文里可能是 Entities，也可能是 Group/Definition/Model。
      def parent_entities(face)
        parent = face.parent
        parent.respond_to?(:entities) ? parent.entities : parent
      end

      def extract_from_faces(faces, entities, kind:, target:, loose_entities:)
        raise BoardError, '没有可用的面，无法识别为板件' if faces.empty?

        # 1) 最大面 = 顶/底面；与它平行、法线相反、面积接近的最大面 = 另一面。
        top = faces.max_by(&:area)
        raise BoardError, '板件顶面面积过小，无法识别' if top.area < MIN_FACE_AREA

        top_normal = top.normal.normalize
        bottom = faces.select do |f|
          next false if f == top
          f.normal.dot(top_normal) < -0.999
        end.max_by(&:area)

        unless bottom
          raise BoardError, '找不到与最大面平行的底面，可能不是等厚板件'
        end

        area_ratio = bottom.area / top.area
        if area_ratio < 0.95
          raise BoardError, '顶面与底面面积不一致（可能有斜边/造型），暂不处理'
        end

        # 2) 厚度 = 两个平行平面的垂直距离。
        delta = bottom.vertices.first.position - top.vertices.first.position
        thickness = delta.dot(top_normal).abs
        if thickness < MIN_THICKNESS
          raise BoardError, '板件厚度接近 0，无法识别为实体板件'
        end

        # 3) 只接受“直边 + 圆弧 + 单一外轮廓”的板件：
        #    - 有内孔/凹槽 -> 重建会丢，直接跳过；
        #    - 面数 != 2 + 外轮廓边数 -> 侧面有开槽/企口/斜边等额外造型，跳过。
        if top.loops.size > 1 || bottom.loops.size > 1
          raise BoardError, '顶面或底面有内部开孔/凹槽，暂不处理（避免重建时丢失）'
        end

        outer = top.outer_loop
        expected_face_count = 2 + outer.edges.size
        if faces.size > expected_face_count
          raise BoardError, '板件侧面或顶面有额外造型（开槽/企口/斜边/分割面等），重建会丢失，已跳过'
        elsif faces.size < expected_face_count
          raise BoardError, '板件几何不完整（面数少于闭合等厚板件所需），已跳过'
        end

        # 4) 建立顶面二维坐标系：u × v = top_normal，二维里逆时针 = 从顶面往下看逆时针。
        origin = Geom::Point3d.new(outer.vertices.first.position)
        u_axis, v_axis = plane_basis(top_normal)

        # 把外轮廓解析成“尖角 / 圆弧”节点序列（已倒过圆角的板件也能识别）。
        items = parse_outline(outer, origin, u_axis, v_axis, top_normal)
        if items.size < 3
          raise BoardError, '顶面轮廓有效角点不足 3 个，无法识别为板件'
        end

        # 5) 记录材质，重建后按“顶面 / 底面 / 侧面”恢复。
        side_faces = faces.reject { |f| f == top || f == bottom }
        materials = {
          top: top.material,
          top_back: top.back_material,
          bottom: bottom.material,
          bottom_back: bottom.back_material,
          side: side_faces.map(&:material).compact.first,
          side_back: side_faces.map(&:back_material).compact.first
        }

        BoardData.new(
          kind: kind,
          target: target,
          entities: entities,
          top_face: top,
          bottom_face: bottom,
          normal: top_normal,
          thickness: thickness,
          origin: origin,
          u_axis: u_axis,
          v_axis: v_axis,
          items: items,
          materials: materials,
          loose_entities: loose_entities,
          layer: (top.layer if top.respond_to?(:layer))
        )
      end

      # 构造平面正交基：u 为任意与法线垂直的单位向量，v = normal × u。
      # 这样 u × v = normal，保证二维逆时针方向与从法线正向看过去的逆时针一致。
      def plane_basis(normal)
        n = normal.normalize
        reference = n.z.abs < 0.9 ? Z_AXIS : X_AXIS
        u = reference.cross(n)
        u.normalize!
        v = n.cross(u)
        v.normalize!
        [u, v]
      end

      def to2d(point, origin, u_axis, v_axis)
        delta = point - origin
        [delta.dot(u_axis), delta.dot(v_axis)]
      end

      def signed_area(points)
        sum = 0.0
        n = points.size
        n.times do |i|
          j = (i + 1) % n
          sum += points[i][0] * points[j][1] - points[j][0] * points[i][1]
        end
        sum / 2.0
      end

      # 把顶面外轮廓解析成节点序列（顺序统一为二维逆时针）。
      def parse_outline(loop, origin, u_axis, v_axis, top_normal)
        verts = loop.vertices.to_a
        raise BoardError, '顶面轮廓顶点不足，无法识别' if verts.size < 3

        edges = ordered_loop_edges(loop, verts)
        pts2d = verts.map { |v| to2d(v.position, origin, u_axis, v_axis) }
        if signed_area(pts2d) < 0.0
          # 轮廓是顺时针：反转顶点顺序，保证后面凹凸判断、圆弧方向都以逆时针为准。
          verts = verts.reverse
          edges = ordered_loop_edges(loop, verts)
        end

        edges.each do |edge|
          curve = edge.curve
          next if curve.nil?
          unless curve.is_a?(Sketchup::ArcCurve)
            raise BoardError, '顶面轮廓包含非圆弧曲线，暂不支持'
          end
          if curve.normal.dot(top_normal).abs < 0.999
            raise BoardError, '顶面轮廓上的圆弧不在顶面平面内，暂不支持'
          end
        end

        n = verts.size
        start = edges.index { |e| !arc_edge?(e) }
        raise BoardError, '顶面轮廓全部由圆弧组成，无法识别角点' if start.nil?

        items = []
        i = 0
        while i < n
          edge = edges[(start + i) % n]
          if arc_edge?(edge)
            curve = edge.curve
            j = i
            while j < n
              e = edges[(start + j) % n]
              break unless arc_edge?(e) && e.curve == curve
              j += 1
            end
            run_verts = (i..j).map { |k| verts[(start + k) % n] }
            items << build_arc_item(curve, run_verts, j - i, origin, u_axis, v_axis)
            i = j
          else
            prev_edge = edges[(start + i - 1) % n]
            unless arc_edge?(prev_edge)
              # 前后两条边都是直线 -> 这个顶点是尖角。
              point = to2d(verts[(start + i) % n].position, origin, u_axis, v_axis)
              items << Outline.corner(point)
            end
            i += 1
          end
        end

        clean_items(items)
      end

      def arc_edge?(edge)
        edge.curve.is_a?(Sketchup::ArcCurve)
      end

      # 按 verts 的顺序找出相邻顶点之间的边（不依赖 Loop#edges 的返回顺序）。
      def ordered_loop_edges(loop, verts)
        map = {}
        loop.edges.each do |edge|
          a, b = edge.vertices
          map[[a.entityID, b.entityID]] = edge
          map[[b.entityID, a.entityID]] = edge
        end
        n = verts.size
        Array.new(n) do |i|
          edge = map[[verts[i].entityID, verts[(i + 1) % n].entityID]]
          raise BoardError, '顶面轮廓不闭合，无法识别' if edge.nil?
          edge
        end
      end

      # 把一段连续属于同一个 ArcCurve 的边还原成圆弧节点。
      def build_arc_item(curve, run_verts, segments, origin, u_axis, v_axis)
        center3d = curve.center
        center2d = to2d(center3d, origin, u_axis, v_axis)
        radius = curve.radius.to_f
        raise BoardError, '顶面圆弧半径无效，已跳过' if radius.nil? || radius <= LEN_EPS

        angles = run_verts.map do |vertex|
          point = to2d(vertex.position, origin, u_axis, v_axis)
          Math.atan2(point[1] - center2d[1], point[0] - center2d[0])
        end

        # 容差放宽到半径的 0.1%，吸收 SketchUp 内部浮点误差。
        tolerance = [LEN_EPS, radius * 1.0e-3].max
        run_verts.each_with_index do |vertex, idx|
          point = to2d(vertex.position, origin, u_axis, v_axis)
          distance = Math.hypot(point[0] - center2d[0], point[1] - center2d[1])
          next if (distance - radius).abs <= tolerance
          raise BoardError, '顶面圆弧几何异常（顶点不在同一圆上），已跳过'
        end

        # 按轮廓走向累加扫过的角度：正值 = 逆时针（凸圆弧），负值 = 凹圆弧。
        sweep = 0.0
        angles.each_cons(2) do |a, b|
          delta = b - a
          delta += 2.0 * Math::PI if delta <= -Math::PI
          delta -= 2.0 * Math::PI if delta > Math::PI
          sweep += delta
        end

        if sweep <= ANGLE_EPS
          raise BoardError, '顶面包含凹圆弧或反向圆弧，暂不支持'
        end
        if sweep >= 2.0 * Math::PI - ANGLE_EPS
          raise BoardError, '顶面包含整圆，暂不支持'
        end

        start_angle = Outline.normalize_angle(angles.first)
        Outline.arc(
          center: center2d,
          radius: radius,
          start_angle: start_angle,
          end_angle: start_angle + sweep,
          segments: segments
        )
      end

      # 去掉重复角点和“共线的中间角点”（例如一条直边被切成两段）。
      def clean_items(items)
        eps2 = LEN_EPS * LEN_EPS

        changed = true
        while changed && items.size > 1
          changed = false
          items.each_with_index do |item, i|
            prev = items[(i - 1) % items.size]
            next unless prev.type == :corner && item.type == :corner
            next unless Vec2.dist2(prev.point, item.point) <= eps2
            items.delete_at(i)
            changed = true
            break
          end
        end

        changed = true
        while changed && items.size > 3
          changed = false
          items.each_with_index do |item, i|
            next unless item.type == :corner
            prev = items[(i - 1) % items.size]
            nxt = items[(i + 1) % items.size]
            next unless prev.type == :corner && nxt.type == :corner

            v1 = Vec2.sub(item.point, prev.point)
            v2 = Vec2.sub(nxt.point, item.point)
            l1 = Vec2.length(v1)
            l2 = Vec2.length(v2)
            next if l1 <= LEN_EPS || l2 <= LEN_EPS

            cross_value = Vec2.cross(v1, v2)
            dot_value = Vec2.dot(v1, v2)
            next unless cross_value.abs <= ANGLE_EPS * l1 * l2 && dot_value > 0.0

            items.delete_at(i)
            changed = true
            break
          end
        end

        items
      end
    end

    # 圆角计算：纯数学，不碰模型。
    module Fillet
      module_function

      # corners: nil -> 所有凸角都倒（批量模式）；
      #          [i, ...] -> 只倒 items 中指定下标的角（单角模式），其余角原样保留。
      def compute(data, radius_mm, segments, corners: nil)
        unless radius_mm.is_a?(Numeric) && radius_mm > 0
          raise BoardError, '圆角半径必须大于 0'
        end
        unless segments.is_a?(Integer) && segments >= 2 && segments <= 64
          raise BoardError, '圆弧分段数必须是 2–64 的整数（建议 8–12）'
        end

        radius = radius_mm.mm
        items = data.items.map(&:dup)
        n = items.size

        corner_indices = []
        items.each_with_index { |item, i| corner_indices << i if item.type == :corner }
        raise BoardError, '轮廓中没有可倒角的尖角' if corner_indices.empty?

        # 逆时针轮廓：左转 = 凸角，右转 = 凹角。
        convex = {}
        corner_indices.each do |i|
          prev_pt = Outline.exit_point(items[(i - 1) % n])
          curr_pt = items[i].point
          next_pt = Outline.entry_point(items[(i + 1) % n])
          v1 = Vec2.sub(curr_pt, prev_pt)
          v2 = Vec2.sub(next_pt, curr_pt)
          l1 = Vec2.length(v1)
          l2 = Vec2.length(v2)
          if l1 <= LEN_EPS || l2 <= LEN_EPS
            raise BoardError, "轮廓第 #{i + 1} 个角相邻边长度异常，无法倒角"
          end
          turn = Vec2.cross(v1, v2)
          if turn.abs <= ANGLE_EPS * l1 * l2
            raise BoardError, "轮廓第 #{i + 1} 个角接近 180°，无法可靠倒角"
          end
          convex[i] = turn > 0.0
        end

        convex_count = convex.values.count(true)
        concave_count = corner_indices.size - convex_count

        targets =
          if corners.nil?
            corner_indices.select { |i| convex[i] }
          else
            list = Array(corners).uniq
            raise BoardError, '没有指定要倒圆角的角' if list.empty?

            list.each do |i|
              unless i.is_a?(Integer) && i >= 0 && i < n && items[i].type == :corner
                raise BoardError, '所选位置不是板件的尖角，无法倒圆角'
              end
              unless convex[i]
                raise BoardError, '所选角是凹角（内凹），不能倒圆角'
              end
            end
            list
          end
        raise BoardError, '轮廓中没有可倒角的凸角' if targets.empty?

        new_items = {}
        tangent_in = {}
        tangent_out = {}

        # 所有目标角都基于“原始 items”计算，避免相邻角互相影响导致判断偏差。
        targets.each do |i|
          curr_pt = items[i].point
          prev_exit = Outline.exit_point(items[(i - 1) % n])
          next_entry = Outline.entry_point(items[(i + 1) % n])

          dir_prev = Vec2.normalize(Vec2.sub(prev_exit, curr_pt))
          dir_next = Vec2.normalize(Vec2.sub(next_entry, curr_pt))
          len_prev = Vec2.length(Vec2.sub(prev_exit, curr_pt))
          len_next = Vec2.length(Vec2.sub(next_entry, curr_pt))
          min_adjacent = [len_prev, len_next].min

          # 需求里的硬规则：半径必须小于相邻边可用长度的一半。
          # 相邻边已经倒过圆角时，可用长度是“到已有圆弧切点”的剩余直线长度。
          if 2.0 * radius >= min_adjacent - LEN_EPS
            raise BoardError,
                  "圆角半径 #{format_mm(radius_mm)} mm 过大：第 #{i + 1} 个角相邻边只有 " \
                  "#{format_mm(min_adjacent.to_mm)} mm，半径必须小于相邻边长的一半" \
                  "（< #{format_mm(min_adjacent.to_mm / 2.0)} mm）"
          end

          cos_theta = [[Vec2.dot(dir_prev, dir_next), -1.0].max, 1.0].min
          theta = Math.acos(cos_theta) # 内角，范围 (0, π)
          if theta < 1.0e-4 || theta > Math::PI - 1.0e-4
            raise BoardError, "轮廓第 #{i + 1} 个角过尖或接近平角，无法倒角"
          end

          half = theta / 2.0
          tan_half = Math.tan(half)
          raise BoardError, "轮廓第 #{i + 1} 个角过尖，无法计算圆角" if tan_half <= 1.0e-9

          # 标准圆角公式：
          #   切线长 t = r / tan(θ/2)
          #   圆心到角点距离 d = r / sin(θ/2)
          #   圆弧扫过角度 = π - θ（外角）
          t = radius / tan_half
          if t >= len_prev - LEN_EPS || t >= len_next - LEN_EPS
            raise BoardError,
                  "圆角半径 #{format_mm(radius_mm)} mm 过大：第 #{i + 1} 个角的切线长度 " \
                  "#{format_mm(t.to_mm)} mm 超过相邻边可用长度" \
                  "（#{format_mm(len_prev.to_mm)} / #{format_mm(len_next.to_mm)} mm），请调小半径"
          end

          d = radius / Math.sin(half)
          bisector = Vec2.normalize(Vec2.add(dir_prev, dir_next))

          center = Vec2.add(curr_pt, Vec2.mul(bisector, d))
          tangent_prev = Vec2.add(curr_pt, Vec2.mul(dir_prev, t))
          tangent_next = Vec2.add(curr_pt, Vec2.mul(dir_next, t))

          start_angle = Outline.normalize_angle(
            Math.atan2(tangent_prev[1] - center[1], tangent_prev[0] - center[0])
          )
          sweep = Math::PI - theta

          new_items[i] = Outline.arc(
            center: center,
            radius: radius,
            start_angle: start_angle,
            end_angle: start_angle + sweep,
            segments: segments
          )
          tangent_in[i] = t
          tangent_out[i] = t
        end

        # 第二道保险：一条边两端都要新倒圆角时，两边的切线长度之和必须小于边长。
        # 对锐角（θ < 90°）来说 t > r，仅靠“r < 边长/2”还不够，这里会兜住。
        targets.each do |i|
          j = (i + 1) % n
          next unless new_items.key?(j)

          edge_length = Vec2.length(Vec2.sub(items[j].point, items[i].point))
          occupied = tangent_out[i] + tangent_in[j]
          if occupied >= edge_length - LEN_EPS
            raise BoardError,
                  "圆角半径 #{format_mm(radius_mm)} mm 过大：第 #{i + 1} 条边只有 " \
                  "#{format_mm(edge_length.to_mm)} mm，两端圆角切线已占 " \
                  "#{format_mm(occupied.to_mm)} mm，请调小半径"
          end
        end

        final_items = items.each_with_index.map { |item, i| new_items[i] || item }
        Profile.new(
          items: final_items,
          filleted: targets,
          convex_count: convex_count,
          concave_count: concave_count,
          radius: radius,
          segments: segments
        )
      end

      # 列出轮廓上所有尖角的状态：{ 角下标 => true(凸角) / false(凹角) }。
      # 交互工具用它给每个角画选择标记（凹角也标出来，但点击时提示不支持）；
      # 与 compute 里的凸凹判断保持同一套算法（逆时针轮廓左转为凸）。
      def corner_states(data)
        items = data.items
        n = items.size
        states = {}
        items.each_with_index do |item, i|
          next unless item.type == :corner

          prev_pt = Outline.exit_point(items[(i - 1) % n])
          curr_pt = item.point
          next_pt = Outline.entry_point(items[(i + 1) % n])
          v1 = Vec2.sub(curr_pt, prev_pt)
          v2 = Vec2.sub(next_pt, curr_pt)
          l1 = Vec2.length(v1)
          l2 = Vec2.length(v2)
          next if l1 <= LEN_EPS || l2 <= LEN_EPS

          turn = Vec2.cross(v1, v2)
          next if turn.abs <= ANGLE_EPS * l1 * l2

          states[i] = turn > 0.0
        end
        states
      end

      def format_mm(value)
        rounded = (value * 100.0).round / 100.0
        if (rounded - rounded.round).abs < 1.0e-9
          rounded.round.to_s
        else
          format('%.2f', rounded).sub(/0+\z/, '').sub(/\.\z/, '')
        end
      end
    end

    # 在指定 Entities 里生成圆角板件（此时 Entities 应该已经清空）。
    module Builder
      module_function

      # 把顶面平面内的二维点换成三维点。
      def to3d(origin, u_axis, v_axis, point2d)
        x, y = point2d
        Geom::Point3d.new(
          origin.x + u_axis.x * x + v_axis.x * y,
          origin.y + u_axis.y * x + v_axis.y * y,
          origin.z + u_axis.z * x + v_axis.z * y
        )
      end

      def rebuild(entities, data, profile, untagged_layer = nil)
        normal = data.normal
        origin = data.origin
        u_axis = data.u_axis
        v_axis = data.v_axis
        thickness = data.thickness
        items = profile.items
        n = items.size

        entry3d = Array.new(n)
        exit3d = Array.new(n)
        ordered_points = []

        # 第一步：圆弧节点用 add_arc 生成真正的圆弧（ArcCurve）；尖角节点直接用角点。
        # 注意 SketchUp 的 add_arc 第二个向量是“法线”，不是 y 轴：
        # 它内部用 normal × vector_u 作为第二轴。
        n.times do |i|
          item = items[i]
          if item.type == :arc
            center3d = to3d(origin, u_axis, v_axis, item.center)
            edges = entities.add_arc(
              center3d, u_axis, normal, item.radius,
              item.start_angle, item.end_angle, item.segments
            )
            if edges.nil? || edges.empty?
              raise BoardError, "第 #{i + 1} 个角的圆弧生成失败"
            end
            pts = edges.map { |edge| edge.start.position }
            pts << edges.last.end.position
            entry3d[i] = pts.first
            exit3d[i] = pts.last
            ordered_points.concat(pts)
          else
            point = to3d(origin, u_axis, v_axis, item.point)
            entry3d[i] = point
            exit3d[i] = point
            ordered_points << point
          end
        end

        # 第二步：用直线把相邻节点的出口/入口连起来。
        # 必须用 add_arc 返回的真实顶点坐标，不能重新用公式算点，
        # 否则浮点误差会让直线和圆弧各自生成一个“几乎重合”的顶点，轮廓闭合不了。
        n.times do |i|
          from = exit3d[i]
          to = entry3d[(i + 1) % n]
          next if (from - to).length.to_f <= LEN_EPS
          entities.add_line(from, to)
        end

        # 第三步：用完整边界点一次性建面。add_arc + add_line 不会自动生成面，
        # 必须 add_face；只要边已存在且闭合，add_face 会复用它们，不会产生重复边。
        ordered_points = dedupe_consecutive(ordered_points)
        if ordered_points.size < 3
          raise BoardError, '圆角轮廓有效点不足 3 个，几何生成失败，已回滚'
        end

        face = entities.add_face(ordered_points)
        if face.nil? || !face.valid?
          raise BoardError, '无法生成圆角轮廓面（可能半径过大导致自相交），已回滚'
        end

        # 让轮廓面法线与板件顶面法线一致，再沿 -normal 推拉厚度，
        # 这样新板件正好占据原来顶面到底面之间的空间；上下端面是两个独立的面。
        face.reverse! if face.normal.dot(normal) < 0.0
        face.pushpull(-thickness)

        faces = entities.grep(Sketchup::Face)
        caps = faces.select { |f| f.normal.dot(normal).abs > 0.999 }
        sides = faces - caps
        if caps.size != 2
          raise BoardError, '推拉后没有形成上下两个独立端面，几何生成失败，已回滚'
        end

        apply_materials(caps, sides, data.materials, normal)
        soften_curved_edges(entities, sides, normal)
        apply_untagged_layer(entities, untagged_layer)
        faces.size
      end

      # 去掉相邻重复点（例如两段圆弧首尾直接相接、中间没有直线段时）。
      def dedupe_consecutive(points)
        result = []
        points.each do |point|
          next if !result.empty? && (result.last - point).length.to_f <= LEN_EPS
          result << point
        end
        result.pop if result.size > 1 && (result.first - result.last).length.to_f <= LEN_EPS
        result
      end

      # SketchUp 新建的几何默认会落到“当前激活图层”上；如果用户当时激活的是
      # 某个家具图层，组内原始几何就会被多打一层标签。这里统一改回 Untagged（图层 0），
      # 标签只留给群组/组件实例本身，符合 SketchUp 的最佳实践。
      def apply_untagged_layer(entities, layer)
        return if layer.nil?

        entities.grep(Sketchup::Face).each do |face|
          face.layer = layer if face.respond_to?(:layer=)
        end
        entities.grep(Sketchup::Edge).each do |edge|
          edge.layer = layer if edge.respond_to?(:layer=)
        end
      end

      def apply_materials(caps, sides, materials, normal)
        caps.each do |cap|
          if cap.normal.dot(normal) > 0
            cap.material = materials[:top] if materials[:top]
            cap.back_material = materials[:top_back] if materials[:top_back]
          else
            cap.material = materials[:bottom] if materials[:bottom]
            cap.back_material = materials[:bottom_back] if materials[:bottom_back]
          end
        end

        return unless materials[:side] || materials[:side_back]

        sides.each do |side|
          side.material = materials[:side] if materials[:side]
          side.back_material = materials[:side_back] if materials[:side_back]
        end
      end

      # 边线显示策略（按用户要求优先保留圆弧轮廓线）：
      #   - 顶/底面圆弧边：soft = false、smooth = false、hidden = false。
      #     圆弧轮廓线清晰可见；顶面/底面与圆弧侧面各自独立，不会因平滑而“联动”
      #     或出现发黑渐变，上下两个端面始终是两个独立的面。
      #   - 圆弧侧面对应的竖直分段棱边：soft = true、smooth = true。
      #     只隐藏侧面上的分段接缝，让圆弧侧面看起来是连续曲面；面本身仍是独立的面。
      def soften_curved_edges(entities, sides, normal)
        entities.grep(Sketchup::Edge).each do |edge|
          next unless edge.curve.is_a?(Sketchup::ArcCurve)
          edge.soft = false
          edge.smooth = false
          edge.hidden = false if edge.respond_to?(:hidden=)
        end

        sides.each do |side|
          next unless side.edges.any? { |edge| edge.curve.is_a?(Sketchup::ArcCurve) }

          side.edges.each do |edge|
            delta = edge.end.position - edge.start.position
            length = delta.length.to_f
            next if length <= LEN_EPS

            # 方向与厚度方向平行 => 竖直棱边。
            next unless delta.dot(normal).abs >= length * 0.999
            edge.soft = true
            edge.smooth = true
          end
        end
      end
    end
  end
end
