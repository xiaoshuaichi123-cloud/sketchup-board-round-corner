# encoding: UTF-8
# frozen_string_literal: true
#
# 板件圆角倒角 —— SketchUp 插件入口（加载器）
#
# 这个文件只做两件事：
#   1. 向 SketchUp 注册扩展（让「扩展程序管理器」能识别、启用/禁用）；
#   2. 把真正的逻辑入口指向 board_round_corner/main.rb。
#
# 为什么加载器和逻辑要分开？
#   - SketchUp 只会自动加载 Plugins 目录下的 .rb 文件，不会递归加载子目录；
#   - 把代码放进子目录，卸载/升级时只删一个文件夹，不会污染其他插件；
#   - 所有代码都在 StudioTools::BoardRoundCorner 命名空间里，避免全局污染。

require 'sketchup.rb'
require 'extensions.rb'

module StudioTools
  module BoardRoundCorner
    # __FILE__ 指向本文件，ROOT 就是插件根目录。
    # 用 unless const_defined? 是为了在 Ruby 控制台重复 load 时不产生常量警告。
    ROOT = File.dirname(__FILE__) unless const_defined?(:ROOT, false)

    # file_loaded? 是 SketchUp 自带的防重复加载标记，避免同一份插件被注册两次。
    unless file_loaded?(__FILE__)
      extension = SketchupExtension.new(
        '板件圆角倒角',
        File.join(ROOT, 'board_round_corner', 'main.rb')
      )
      extension.version     = '1.3.0'
      extension.creator     = 'StudioTools'
      extension.description = '把选中的板件倒成圆角：选中板件后每个角显示圆环标记，点击哪个圆环就只倒哪个角（其余角不变）；也支持全部凸角批量；保留厚度与可见圆弧轮廓线。菜单与工具栏按钮均带统一风格图标。'

      # 第二个参数 true 表示注册后立即启用（首次安装就能直接用菜单）。
      Sketchup.register_extension(extension, true)
      file_loaded(__FILE__)
    end
  end
end
