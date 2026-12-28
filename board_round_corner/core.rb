# encoding: UTF-8
# frozen_string_literal: true
#
# 流程编排：校验选区 -> 询问共用组件 -> 在一个撤销事务里批量重建。
#
# 这一层不弹任何窗口（UI 相关代码都在 main.rb），
# 所以自动化测试可以直接调用 Core.process，不需要人工点 inputbox / messagebox。

require 'sketchup.rb'
require_relative 'geometry'

module StudioTools
  module BoardRoundCorner
    module Core
      Result = Struct.new(:processed, :skipped, keyword_init: true) unless const_defined?(:Result, false)

      module_function

      # 参数：
      #   model            Sketchup.active_model
      #   selection        当前选区（数组或 Selection）
      #   radius_mm        圆角半径（毫米，Float/Integer）
      #   segments         圆弧分段数（2–64）
      #   unique_choice    可选回调 ->(entity, shared_count) { true/false }
      #                    被多个实例共用的组件，是否转为独立组件；不传则一律跳过（安全默认）
      #   corner_selector  可选回调 ->(entity, data) { [item_index, ...] }
      #                    返回要倒圆角的角（data.items 下标）；不传 = 所有凸角都倒（批量模式）
      #
      # 返回 Result：
      #   processed: [{ label:, convex:, concave:, filleted:, corners:, segments: }]
      #   skipped:   [{ label:, reason: }]
      def process(model, selection, radius_mm:, segments:, unique_choice: nil, corner_selector: nil)
        result = Result.new(processed: [], skipped: [])
        targets = selection.respond_to?(:to_a) ? selection.to_a : Array(selection)

        jobs = []
        seen_face_components = {}

        targets.each_with_index do |entity, index|
          label = describe_entity(entity, index)

          begin
            case entity
            when Sketchup::Group, Sketchup::ComponentInstance
              shared_count = shared_instance_count(entity)
              needs_unique = shared_count > 1

              if needs_unique
                allow = unique_choice ? unique_choice.call(entity, shared_count) : false
                unless allow
                  result.skipped << {
                    label: label,
                    reason: "被 #{shared_count} 个实例共用，未转为独立组件，已跳过"
                  }
                  next
                end
              end

              # 先在“只读”状态把数据算完，算不出来就不进事务、不动模型。
              data = Extractor.extract_instance(entity)
              corners = corner_selector ? corner_selector.call(entity, data) : nil
              profile = Fillet.compute(data, radius_mm, segments, corners: corners)
              jobs << {
                kind: :instance,
                entity: entity,
                data: data,
                profile: profile,
                needs_unique: needs_unique,
                corner_selector: corner_selector,
                label: label
              }

            when Sketchup::Face
              data = Extractor.extract_face(entity)
              # 同一块散面实体可能被选中了多个面，只处理一次，避免重复建组。
              key = data.loose_entities.map(&:persistent_id).sort
              if seen_face_components[key]
                result.skipped << {
                  label: label,
                  reason: '与前面选中的面属于同一块板件，已合并处理'
                }
                next
              end
              seen_face_components[key] = true

              corners = corner_selector ? corner_selector.call(entity, data) : nil
              profile = Fillet.compute(data, radius_mm, segments, corners: corners)
              jobs << {
                kind: :face,
                entity: entity,
                data: data,
                profile: profile,
                needs_unique: false,
                corner_selector: corner_selector,
                label: label
              }

            else
              result.skipped << {
                label: label,
                reason: "不是群组、组件或面（实际为 #{entity.typename}），无法识别为板件"
              }
            end
          rescue BoardError => e
            result.skipped << { label: label, reason: e.message }
          end
        end

        return result if jobs.empty?

        # 所有板件放在同一个事务里：用户按一次 Ctrl+Z 就能整体撤销。
        # 第二个参数 true 表示禁用界面刷新，批量处理时更快，也避免中途闪烁。
        untagged_layer = model.layers[0]
        model.start_operation('板件圆角倒角', true)
        begin
          jobs.each do |job|
            if job[:kind] == :instance
              job[:result_entity] = apply_instance_job(job, radius_mm, segments, untagged_layer)
            else
              # 散面会换成新群组：把新实体带回去，交互工具才能在处理完一个角后
              # 继续在新群组上标出剩下的角。
              job[:result_entity] = apply_face_job(job, untagged_layer)
            end

            profile = job[:profile]
            result.processed << {
              label: job[:label],
              entity: job[:result_entity],
              convex: profile.convex_count,
              concave: profile.concave_count,
              filleted: profile.filleted.size,
              corners: profile.filleted,
              segments: profile.segments
            }
          end
          model.commit_operation
        rescue Exception => e # rubocop:disable Lint/RescueException
          # 只要中途任何一步失败，整批回滚，绝不留下半块被清空的板件。
          model.abort_operation
          result.processed.clear
          result.skipped << {
            label: '本次操作',
            reason: "几何生成失败，已回滚，模型未改动：#{e.message}"
          }
        end

        result
      end

      # 群组 / 组件：先确保定义独立，再清空定义内几何并重建。
      # 实例自身的 Transformation 不碰，位置/旋转/缩放原样保留。
      def apply_instance_job(job, radius_mm, segments, untagged_layer = nil)
        entity = job[:entity]

        if job[:needs_unique]
          make_unique!(entity)
          # make_unique 之后 definition 换成了新的，之前提取的 Entities 引用已失效，
          # 必须重新提取一次；参数已经校验过，正常不会失败。
          data = Extractor.extract_instance(entity)
          corners = job[:corner_selector] ? job[:corner_selector].call(entity, data) : nil
          profile = Fillet.compute(data, radius_mm, segments, corners: corners)
        else
          data = job[:data]
          profile = job[:profile]
        end

        data.entities.clear!
        Builder.rebuild(data.entities, data, profile, untagged_layer)
        job[:profile] = profile
        entity
      end

      # 散面：在原位置新建一个群组装圆角板件，再删掉原来的连通散面。
      # 新群组使用世界坐标、变换为单位矩阵，所以位置与原来完全重合。
      def apply_face_job(job, untagged_layer = nil)
        data = job[:data]
        profile = job[:profile]
        parent_entities = data.entities

        group = parent_entities.add_group
        group.name = '圆角板件' if group.respond_to?(:name=)
        # 散面转群组时，把原来散面所在的图层交给群组，组内几何仍用 Untagged。
        if data.layer && group.respond_to?(:layer=)
          group.layer = data.layer
        end
        Builder.rebuild(group.entities, data, profile, untagged_layer)

        # 先建好新板件再删旧的；旧几何在事务里，可整体撤销。
        data.loose_entities.each do |entity|
          entity.erase! if entity.valid?
        end
        group
      end

      # 定义被多个实例共用时，让当前实例拥有独立定义。
      def make_unique!(entity)
        unless entity.respond_to?(:make_unique)
          raise BoardError, '当前 SketchUp 版本不支持 make_unique，无法安全转为独立组件'
        end
        entity.make_unique
      end

      def shared_instance_count(entity)
        entity.definition.instances.size
      rescue StandardError
        1
      end

      # 判断选中的边是不是某个尖角上“连接顶面与底面”的竖直角色边；
      # 是则返回该角在 data.items 中的下标，否则返回 nil。
      def corner_index_from_edge(data, edge)
        return nil unless edge.is_a?(Sketchup::Edge) && edge.valid?

        a = edge.start.position
        b = edge.end.position
        tolerance = (LEN_EPS * 10.0).to_f

        data.items.each_with_index do |item, i|
          next unless item.type == :corner

          top = Builder.to3d(data.origin, data.u_axis, data.v_axis, item.point)
          bottom = top.offset(data.normal, -data.thickness)
          # 注意：SketchUp 的 Point3d#distance 返回 Length，Length 之间直接比较不可靠，
          # 统一转成 Float（英寸）再比。
          top_match = a.distance(top).to_f <= tolerance && b.distance(bottom).to_f <= tolerance
          bottom_match = a.distance(bottom).to_f <= tolerance && b.distance(top).to_f <= tolerance
          return i if top_match || bottom_match
        end
        nil
      end

      # 从“选中的竖直角色边”反推出要倒的板件与角下标。
      # active_path 非空表示正在编辑某个群组/组件；为空表示顶层（含散面）。
      def corner_from_edges(model, active_path, edges)
        list = Array(edges).select { |e| e.is_a?(Sketchup::Edge) && e.valid? }
        raise BoardError, '请先选中板件角的竖直边（连接顶面与底面的那条边）' if list.empty?

        if active_path && !active_path.empty?
          unless active_path.size == 1 &&
                 (active_path.last.is_a?(Sketchup::Group) || active_path.last.is_a?(Sketchup::ComponentInstance))
            raise BoardError, '请在单个板件群组/组件内选中角边，或退出编辑后用点击选角'
          end
          entity = active_path.last
          data = Extractor.extract_instance(entity)
        else
          face = list.map { |e| e.faces.first }.compact.first
          raise BoardError, '选中的边不属于任何板件面，请选中板件角的竖直边' if face.nil?

          entity = face
          data = Extractor.extract_face(face)
        end

        indices = list.map { |edge| corner_index_from_edge(data, edge) }
        if indices.any?(&:nil?)
          raise BoardError, '选中的边不是板件的竖直角色边：请选中某个角上连接顶面和底面的那条竖直边'
        end

        indices.uniq!
        raise BoardError, '一次只能倒一个角：请只选中一条竖直角色边' if indices.size != 1

        { entity: entity, index: indices.first, data: data }
      end

      def describe_entity(entity, index)
        case entity
        when Sketchup::Group
          name = entity.name.to_s.strip
          name.empty? ? "群组 ##{index + 1}" : "群组「#{name}」"
        when Sketchup::ComponentInstance
          name = entity.name.to_s.strip
          name = entity.definition.name.to_s.strip if name.empty?
          name.empty? ? "组件 ##{index + 1}" : "组件「#{name}」"
        when Sketchup::Face
          "面 ##{index + 1}"
        else
          "#{entity.typename} ##{index + 1}"
        end
      end
    end
  end
end
