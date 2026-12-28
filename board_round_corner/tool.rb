# encoding: UTF-8
# frozen_string_literal: true
#
# 单角圆角交互工具（v1.2.2）：
#   - 选中板件后执行命令，工具立刻在“每一个尖角”上画一个圆环标记（屏幕坐标，始终可见）；
#   - 鼠标移到圆环上 -> 圆环放大高亮，并按上次半径/分段数预览圆弧（超限变红）；
#   - 点击圆环 -> 输入半径/分段数 -> 只倒这一个角，其余角保持不变；
#   - 凹角也标出来（灰色圆环），点击只提示不支持，不会改动模型；
#   - 可以连续点击多个角；按 Esc 退出；
#   - 点到圆环以外（另一块板件 / 空白处）立刻退出工具并恢复普通选择，
#     选中的就是你刚点的对象，重新点菜单即可处理新板件（v1.2.1）；
#   - 标记 / 预览坐标统一按群组/组件实例的 Transformation 换算到世界坐标，
#     移动、旋转、缩放过的板件圆环也准确落在它自己的角上（v1.2.2）。
#
# 为什么用 draw2d（屏幕坐标）而不是 3D 画线：
#   1) 旧版只在鼠标靠近角点 55px 内才临时画一个 3D 小圆环，用户不 hover 到角上
#      根本看不到标记，等于没法选角；
#   2) draw2d 画在视口最上层，不会被板件遮挡，圆环大小按像素固定，缩放后也看得清。

require 'sketchup.rb'

module StudioTools
  module BoardRoundCorner
    # 一个角的选择标记（每个尖角一个，位置在竖直角色边的中点）。
    Marker = Struct.new(:entity, :data, :corner_index, :point, :convex, :key) unless const_defined?(:Marker, false)

    # 注意：SketchUp Ruby API 没有 Sketchup::Tool 这个父类，工具就是“鸭子类型”的普通对象。
    class CornerPickTool
      # 屏幕像素尺寸：圆环半径 / 命中半径（点击落在这个范围内算点中该标记）。
      RING_PIXELS         = 14 unless const_defined?(:RING_PIXELS, false)
      HOVER_RING_PIXELS   = 19 unless const_defined?(:HOVER_RING_PIXELS, false)
      CONCAVE_RING_PIXELS = 10 unless const_defined?(:CONCAVE_RING_PIXELS, false)
      HIT_PIXELS          = 28 unless const_defined?(:HIT_PIXELS, false)
      MARKER_SEGMENTS     = 28 unless const_defined?(:MARKER_SEGMENTS, false)

      NORMAL_COLOR  = Sketchup::Color.new(255, 140, 0) unless const_defined?(:NORMAL_COLOR, false)
      HOVER_COLOR   = Sketchup::Color.new(255, 70, 0) unless const_defined?(:HOVER_COLOR, false)
      CONCAVE_COLOR = Sketchup::Color.new(150, 150, 150) unless const_defined?(:CONCAVE_COLOR, false)
      PREVIEW_COLOR = Sketchup::Color.new(255, 140, 0) unless const_defined?(:PREVIEW_COLOR, false)
      INVALID_COLOR = Sketchup::Color.new(220, 60, 60) unless const_defined?(:INVALID_COLOR, false)

      attr_reader :markers, :hover, :boards, :reason, :active

      # candidates：启动命令前已选中的板件（群组/组件/面）。
      def initialize(candidates = nil)
        @model = Sketchup.active_model
        @boards = Array(candidates).select { |e| e.valid? }
        @cache = {}
        @errors = {}
        @markers = []
        @reason = nil
        @hover = nil
        @hover_key = nil
        @active = false
        build_markers!
      end

      def activate
        @model = Sketchup.active_model
        @active = true
        if @markers.empty?
          set_status(@reason || '没有可选的角（Esc 退出）')
        else
          set_status("已标出 #{@markers.size} 个角（圆环标记）：点击哪个圆环就只倒哪个角；Esc 退出")
        end
        @model.active_view.invalidate
      end

      def deactivate(view)
        @active = false
        @hover = nil
        @hover_key = nil
        view.invalidate if view
      end

      # 返回 false 让 SketchUp 正常退出工具（按 Esc 回到选择工具）。
      def onCancel(_flags, _view)
        false
      end

      def onMouseMove(_flags, x, y, view)
        marker = marker_at(view, x, y)
        key = marker && marker.key
        return if key == @hover_key

        @hover_key = key
        @hover = marker
        view.invalidate
      end

      def onLButtonDown(_flags, x, y, view)
        marker = marker_at(view, x, y)
        if marker.nil?
          # 点到了圆环以外（比如另一块板件、空白处）：退出本工具，回到普通选择，
          # 并把点中的对象选中，用户重新点菜单就能处理新板件。
          exit_to_selection(view, x, y)
          return
        end

        unless marker.convex
          set_status('这个角是凹角（内凹），暂不支持倒圆角；请点橙色圆环标记的凸角')
          return
        end

        inputs = StudioTools::BoardRoundCorner.prompt_inputs
        return if inputs.nil?

        radius_mm, segments = inputs
        result = perform_pick(marker, radius_mm, segments)
        view.invalidate

        StudioTools::BoardRoundCorner.show_result(result)
        left = @markers.count(&:convex)
        set_status(
          if left.positive?
            "已处理。还剩 #{left} 个可选角，继续点击圆环，或按 Esc 退出"
          else
            '所有凸角都已处理，按 Esc 退出'
          end
        )
      end

      # 退出工具并恢复普通选择：选中刚点击的对象（群组/组件/面），空白处则清空选区。
      # 为什么在 onLButtonDown 里主动切回选择工具：
      #   工具保持激活时，SketchUp 不会把点击交给选择工具；用户点另一块板件时
      #   如果什么都不做，圆环还停在旧板件上，看起来就像“没退出、卡住了”。
      def exit_to_selection(view, x, y)
        entity = picked_entity(view, x, y)
        @model.select_tool(nil)
        # 确保回到“选择”工具：部分版本 select_tool(nil) 会恢复到上一个工具。
        begin
          Sketchup.send_action('selectSelectionTool:')
        rescue StandardError
          nil
        end
        if entity && entity.valid?
          @model.selection.clear
          @model.selection.add(entity)
          set_status('已退出单角圆角。已选中这块板件，重新点「板件单角圆角（点击选角）」即可处理它')
        else
          @model.selection.clear
          set_status('已退出单角圆角。选中板件后重新点「板件单角圆角（点击选角）」')
        end
        view.invalidate
      end

      # 只处理 marker 指定的那一个角，返回 Core 的 Result（不弹结果窗，方便测试直接调用）。
      def perform_pick(marker, radius_mm, segments)
        entity = marker.entity
        result = StudioTools::BoardRoundCorner::Core.process(
          @model, [entity],
          radius_mm: radius_mm,
          segments: segments,
          unique_choice: StudioTools::BoardRoundCorner.method(:ask_unique),
          corner_selector: ->(_entity, _data) { [marker.corner_index] }
        )

        # 散面倒角后会换成新群组（旧面被删掉）：把列表里的旧实体换成新实体，
        # 这样剩下的角还能继续标出来、继续点。
        processed = result.processed.first
        new_entity = processed && processed[:entity]
        if new_entity && new_entity.valid? && !entity.valid?
          idx = @boards.index(entity)
          @boards[idx] = new_entity if idx
        end
        @boards.select!(&:valid?)
        @cache.clear
        @errors.clear
        build_markers!
        @hover = nil
        @hover_key = nil
        result
      end

      # 按屏幕坐标找最近的标记；超出 HIT_PIXELS 返回 nil。
      def marker_at(view, x, y)
        best = nil
        best_distance = HIT_PIXELS.to_f
        @markers.each do |marker|
          screen = view.screen_coords(marker.point)
          distance = Math.hypot(screen.x - x, screen.y - y)
          next if distance > best_distance

          best_distance = distance
          best = marker
        end
        best
      end

      # 临时图形：所有角的圆环标记 + 悬停角的圆弧预览（全部用屏幕坐标绘制）。
      # 兼容 draw(view) 与 draw(flags, view) 两种回调参数。
      def draw(*args)
        view = args.last.is_a?(Sketchup::View) ? args.last : @model.active_view
        return if view.nil? || @markers.empty?

        hovered = @hover
        preview_ok = nil
        preview_ok = draw_preview(view, hovered) if hovered && hovered.convex

        @markers.each do |marker|
          if hovered && hovered.key == marker.key
            color =
              if marker.convex
                preview_ok ? HOVER_COLOR : INVALID_COLOR
              else
                CONCAVE_COLOR
              end
            draw_marker(view, marker, color, true)
          else
            draw_marker(view, marker, marker.convex ? NORMAL_COLOR : CONCAVE_COLOR, false)
          end
        end
      end

      private

      # 根据 @boards 重新生成所有角的标记。
      def build_markers!
        @markers = []
        @reason = nil
        @boards.select!(&:valid?)

        @boards.each do |entity|
          data = data_for(entity)
          if data.nil?
            label = Core.describe_entity(entity, 0)
            detail = @errors[entity.persistent_id]
            @reason ||= detail ? "#{label}：#{detail}" : "#{label} 无法识别为板件"
            next
          end

          states = Fillet.corner_states(data)
          if states.empty?
            @reason ||= "#{Core.describe_entity(entity, 0)} 没有可倒角的尖角（可能已经全部倒圆）"
            next
          end

          states.each do |i, convex|
            top = Builder.to3d(data.origin, data.u_axis, data.v_axis, data.items[i].point)
            # 标记放在竖直角色边的中点：从顶面、底面、侧面看都在同一个角上，一个角只出一个环。
            local = top.offset(data.normal, -data.thickness / 2.0)
            # Extractor 提取的是群组/组件“定义内部”的局部坐标；不换算到世界坐标的话，
            # 移动过的板件圆环会画在它移动前的位置（看起来就是停在第一块板件上）。
            point = world_point(entity, local)
            @markers << Marker.new(entity, data, i, point, convex, marker_key(entity, point))
          end
        end
        @markers
      end

      # 鼠标下面的顶层对象：群组/组件实例、顶层散面；嵌套时返回最外层群组/组件。
      def picked_entity(view, x, y)
        pick_helper = view.pick_helper
        pick_helper.do_pick(x, y)
        pick_helper.count.times do |i|
          leaf = pick_helper.leaf_at(i)
          next unless leaf.is_a?(Sketchup::Face)

          path = pick_helper.path_at(i)
          if path.size == 1
            return leaf
          elsif path[0].is_a?(Sketchup::Group) || path[0].is_a?(Sketchup::ComponentInstance)
            return path[0]
          end
        end
        nil
      end

      # 标记的唯一标识：实体 + 角点位置（不用 items 下标，因为重建后下标会变，
      # 同一位置剩下的角必须保持同一个 key）。
      def marker_key(entity, point)
        [entity.persistent_id, point.x.round(6), point.y.round(6), point.z.round(6)]
      end

      def draw_marker(view, marker, color, hovered)
        screen = view.screen_coords(marker.point)
        cx = screen.x.to_f
        cy = screen.y.to_f
        radius =
          if hovered
            HOVER_RING_PIXELS
          else
            marker.convex ? RING_PIXELS : CONCAVE_RING_PIXELS
          end

        view.drawing_color = color
        view.line_width = hovered ? 4 : 2
        view.draw2d(GL_LINE_LOOP, circle_points(cx, cy, radius, MARKER_SEGMENTS))

        # 圆心小点：未悬停时是个小圈，悬停时加粗，提示“这个角可以点”。
        view.line_width = hovered ? 4 : 1
        view.draw2d(GL_LINE_LOOP, circle_points(cx, cy, hovered ? 5.0 : 2.5, 12))
      end

      def draw_preview(view, marker)
        data = marker.data
        radius_mm = StudioTools::BoardRoundCorner.last_radius_mm
        segments = StudioTools::BoardRoundCorner.last_segments
        profile = Fillet.compute(data, radius_mm, segments, corners: [marker.corner_index])
        arc_item = profile.items[marker.corner_index]

        view.drawing_color = PREVIEW_COLOR
        view.line_width = 3
        view.draw2d(GL_LINE_STRIP, arc_screen_points(view, marker.entity, data, arc_item, 0.0))
        view.draw2d(GL_LINE_STRIP, arc_screen_points(view, marker.entity, data, arc_item, -data.thickness))
        true
      rescue BoardError
        false
      end

      def arc_screen_points(view, entity, data, arc_item, offset)
        segments = arc_item.segments
        sweep = arc_item.end_angle - arc_item.start_angle
        points = []
        (0..segments).each do |k|
          angle = arc_item.start_angle + sweep * k.to_f / segments
          point2d = Outline.arc_point(arc_item, angle)
          point3d = Builder.to3d(data.origin, data.u_axis, data.v_axis, point2d)
          point3d = point3d.offset(data.normal, offset) if offset != 0.0
          screen = view.screen_coords(world_point(entity, point3d))
          points << [screen.x.to_f, screen.y.to_f]
        end
        points
      end

      def circle_points(cx, cy, radius, segments)
        points = []
        segments.times do |k|
          angle = 2.0 * Math::PI * k / segments
          points << [cx + radius * Math.cos(angle), cy + radius * Math.sin(angle)]
        end
        points
      end

      # 板件局部坐标 -> 世界坐标。
      # 为什么必须做这一步：Extractor.extract_instance 只读定义内部的几何（局部坐标），
      # 板件被移动/旋转/缩放后，偏移量记录在实例的 Transformation 上；Core 重建时保留实例
      # 变换不动，所以几何位置是对的，但标记和预览必须自己乘上这个变换才会落在板件上。
      # 散面本身就是世界坐标，不需要变换。
      def world_point(entity, point)
        if entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
          point.transform(entity.transformation)
        else
          point
        end
      end

      def data_for(entity)
        return nil unless entity.valid?

        key = entity.persistent_id
        return @cache[key] if @cache.key?(key)

        @cache[key] =
          case entity
          when Sketchup::Group, Sketchup::ComponentInstance
            Extractor.extract_instance(entity)
          when Sketchup::Face
            Extractor.extract_face(entity)
          end
      rescue BoardError => e
        @errors[key] = e.message
        @cache[key] = nil
      end

      def set_status(text)
        Sketchup.set_status_text(text) if Sketchup.respond_to?(:set_status_text)
      rescue StandardError
        nil
      end
    end
  end
end
