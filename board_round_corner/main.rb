# encoding: UTF-8
# frozen_string_literal: true
#
# 插件入口逻辑：菜单命令、输入框、共用组件确认、结果汇总。
# 真正的几何计算在 geometry.rb，事务编排在 core.rb，点击选角工具在 tool.rb。

require 'sketchup.rb'
require_relative 'version'
require_relative 'geometry'
require_relative 'core'
require_relative 'tool'

module StudioTools
  module BoardRoundCorner
    # 记住本次 SketchUp 会话里上次输入的参数，下次打开输入框直接带出来。
    @last_radius_mm = 20.0 unless instance_variable_defined?(:@last_radius_mm)
    @last_segments  = 8 unless instance_variable_defined?(:@last_segments)
    @ui_registered  = false unless instance_variable_defined?(:@ui_registered)

    class << self
      def last_radius_mm
        @last_radius_mm || 20.0
      end

      def last_segments
        @last_segments || 8
      end

      # 批量模式（菜单：板件全部凸角圆角）：选中板件后一次性倒所有凸角。
      def run
        model = Sketchup.active_model
        return unless model

        active_path = model.active_path
        if active_path && !active_path.empty?
          UI.messagebox('请先退出群组/组件编辑状态，回到顶层后再选中板件。')
          return
        end

        selection = model.selection.to_a
        if selection.empty?
          UI.messagebox('请先选中一块板件（群组、组件或面）')
          return
        end

        inputs = prompt_inputs
        return if inputs.nil?

        radius_mm, segments = inputs
        result = Core.process(
          model, selection,
          radius_mm: radius_mm,
          segments: segments,
          unique_choice: method(:ask_unique)
        )
        show_result(result)
      rescue StandardError => e
        report_error(e)
      end

      # 单角模式（菜单：板件单角圆角）：
      #   1) 选区里有“竖直角色边” -> 直接倒这个角（可在群组/组件编辑状态里用）；
      #   2) 否则 -> 启动点击选角工具：点板件上某个角，只倒那个角。
      def run_single
        model = Sketchup.active_model
        return unless model

        selection = model.selection.to_a
        edges = selection.grep(Sketchup::Edge)

        unless edges.empty?
          process_selected_corner_edges(model, model.active_path, edges)
          return
        end

        active_path = model.active_path
        if active_path && !active_path.empty?
          UI.messagebox(
            "当前在群组/组件编辑状态。\n" \
            "请先选中板件某个角的竖直边（连接顶面和底面的那条边）再执行；\n" \
            "或退出编辑回到顶层，用点击选角。"
          )
          return
        end

        candidates = selection.select do |e|
          e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance) || e.is_a?(Sketchup::Face)
        end
        if candidates.empty?
          UI.messagebox(
            "请先选中要倒角的板件（群组、组件或面），\n" \
            "再执行「板件单角圆角（点击选角）」。\n" \
            "选中后每个角会出现一个圆环标记，点哪个圆环就只倒哪个角。"
          )
          return
        end

        tool = CornerPickTool.new(candidates)
        if tool.markers.empty?
          UI.messagebox("选中的对象没有可选的角：\n#{tool.reason || '未识别到等厚板件'}")
          return
        end

        model.select_tool(tool)
      rescue StandardError => e
        report_error(e)
      end

      # 处理“选中了竖直角色边”的情况。
      def process_selected_corner_edges(model, active_path, edges)
        info =
          begin
            Core.corner_from_edges(model, active_path, edges)
          rescue BoardError => e
            UI.messagebox(e.message)
            return
          end

        inputs = prompt_inputs
        return if inputs.nil?

        radius_mm, segments = inputs
        index = info[:index]
        result = Core.process(
          model, [info[:entity]],
          radius_mm: radius_mm,
          segments: segments,
          unique_choice: method(:ask_unique),
          corner_selector: ->(_entity, _data) { [index] }
        )
        show_result(result)
      end

      # 弹出 UI.inputbox；取消返回 nil，输入不合法会提示并重新弹出。
      def prompt_inputs
        loop do
          result = UI.inputbox(
            ['圆角半径 (mm)：', '圆弧分段数（2–64，建议 8–12）：'],
            [@last_radius_mm.to_s, @last_segments.to_s],
            '板件圆角倒角'
          )
          return nil if result == false || result.nil?

          radius_mm = parse_radius_mm(result[0])
          if radius_mm.nil?
            UI.messagebox("圆角半径输入无效。\n请输入大于 0 的数字，单位 mm，例如 20 或 20mm。")
            next
          end

          segments = parse_segments(result[1])
          if segments.nil?
            UI.messagebox("圆弧分段数输入无效。\n请输入 2–64 的整数，建议 8–12。")
            next
          end

          @last_radius_mm = radius_mm
          @last_segments = segments
          return [radius_mm, segments]
        end
      end

      # 只接受“数字 + 可选 mm”，避免把 20 当成 20 英寸，也避免误输入其他单位。
      def parse_radius_mm(value)
        text = value.to_s.strip
        match = /\A(\d+(?:\.\d+)?)\s*(?:mm)?\z/i.match(text)
        return nil unless match

        number = match[1].to_f
        return nil if number <= 0.0 || number > 100_000.0
        number
      end

      def parse_segments(value)
        text = value.to_s.strip
        return nil unless /\A\d+\z/.match?(text)

        number = text.to_i
        number.between?(2, 64) ? number : nil
      end

      # 被多个实例共用的组件：问用户是否“转为独立组件再倒角”。
      # 默认不直接改，避免把场景里其他同型号板件一起改坏。
      def ask_unique(entity, shared_count)
        label = Core.describe_entity(entity, 0)
        message =
          "#{label} 被 #{shared_count} 个实例共用。\n\n" \
          "直接倒角会同时改到其他实例。\n" \
          "是否先转为独立组件，再只给当前选中的这一块倒角？\n\n" \
          "「是」：仅当前实例倒角\n" \
          "「否」：跳过这个实例"
        UI.messagebox(message, UI::MB_YESNO) == UI::IDYES
      end

      # 同时输出到 Ruby 控制台和弹窗，用户不用翻控制台也能看到跳过原因。
      def show_result(result)
        processed = result.processed
        skipped = result.skipped

        lines = []
        lines << (processed.empty? ? '板件圆角倒角：没有处理任何板件' : '板件圆角倒角完成')
        lines << "成功处理：#{processed.size} 块；跳过：#{skipped.size} 块"

        processed.each do |item|
          extra = item[:concave].to_i > 0 ? "，保留 #{item[:concave]} 个凹角" : ''
          filleted = item[:filleted] || item[:convex]
          if filleted < item[:convex].to_i
            lines << "· #{item[:label]}：仅倒 #{filleted} 个角 × #{item[:segments]} 段（其余角保持不变）#{extra}"
          else
            lines << "· #{item[:label]}：#{filleted} 个圆角 × #{item[:segments]} 段#{extra}"
          end
        end

        unless skipped.empty?
          lines << ''
          lines << '跳过原因：'
          skipped.each { |item| lines << "· #{item[:label]}：#{item[:reason]}" }
        end

        summary = lines.join("\n")
        puts summary
        UI.messagebox(summary)
      end

      def report_error(error)
        UI.messagebox("板件圆角倒角发生错误：\n#{error.class}: #{error.message}")
        puts "[BoardRoundCorner] #{error.class}: #{error.message}"
        puts error.backtrace.first(10).join("\n")
      end
    end

    # 图标目录：插件目录下的 icons/（24px 给工具栏小图标，32px 给大图标/高分屏）。
    ICONS_DIR = File.expand_path('icons', __dir__) unless const_defined?(:ICONS_DIR, false)

    # 给命令挂图标。文件缺失时静默跳过，保证没有图标资源也能正常加载菜单。
    def self.attach_icons(command, basename)
      small = File.join(ICONS_DIR, "#{basename}_24.png")
      large = File.join(ICONS_DIR, "#{basename}_32.png")
      command.small_icon = small if File.exist?(small)
      command.large_icon = large if File.exist?(large)
    end

    # 注册菜单 + 工具栏。用实例变量防止 Ruby 控制台重复 load main.rb 时菜单/工具栏出现多份。
    unless @ui_registered
      single_command = UI::Command.new('板件单角圆角（点击选角）') { StudioTools::BoardRoundCorner.run_single }
      single_command.tooltip = '板件单角圆角（点击选角）：选中板件后执行，每个角出现圆环标记，点哪个圆环就只倒哪个角'
      single_command.status_bar_text = '先选中板件，再点本命令；每个角出现圆环标记，点击圆环即可'
      single_command.menu_text = '板件单角圆角（点击选角）'
      attach_icons(single_command, 'single_corner')

      batch_command = UI::Command.new('板件全部凸角圆角（批量）') { StudioTools::BoardRoundCorner.run }
      batch_command.tooltip = '板件全部凸角圆角（批量）：把选中板件的所有凸角一起倒成圆角（保留厚度与位置）'
      batch_command.status_bar_text = '选中群组、组件或面，输入圆角半径与圆弧分段数'
      batch_command.menu_text = '板件全部凸角圆角（批量）'
      attach_icons(batch_command, 'batch_corner')

      @single_command = single_command
      @batch_command = batch_command
      plugins_menu = UI.menu('Plugins')
      tools_menu = plugins_menu.add_submenu('StudioTools 板件工具')
      tools_menu.add_item(single_command)
      tools_menu.add_item(batch_command)

      # 工具栏：只有图标的按钮，靠 tooltip + 状态栏文字（已在上方设置）作为无障碍标签。
      # 单独包一层 rescue：老版本或异常环境下工具栏建不出来时，菜单仍然可用。
      begin
        # 注意：SketchUp 2026 的 UI.toolbar 只接受 1 个参数（工具栏名称），不要再传图标路径。
        toolbar = UI.toolbar('StudioTools 板件工具')
        toolbar.add_item(single_command)
        toolbar.add_item(batch_command)
        toolbar.show
        @toolbar = toolbar
        # 为什么启动后还要再 show 几次：
        #   扩展在 SketchUp 启动早期就加载了，这时 show 出来的浮动工具栏，按钮会一直显示成灰色（禁用态），
        #   等主窗口和工具栏布局初始化完之后重新 show 一次，才会恢复成彩色可点状态（2026 实测）。
        #   各机器启动耗时不同，所以在前 12 秒里每秒 show 一次（对已显示的工具栏无副作用），
        #   之后自动停掉，不会一直占定时器。
        attempts = 0
        timer = UI.start_timer(1.0, true) do
          attempts += 1
          begin
            toolbar.show
          rescue StandardError
            nil
          end
          UI.stop_timer(timer) if attempts >= 12
        end
      rescue StandardError
        @toolbar = nil
      end

      @ui_registered = true
    end
  end
end
