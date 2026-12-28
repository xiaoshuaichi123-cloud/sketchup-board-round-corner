# encoding: UTF-8
require 'sketchup.rb'
WORKSPACE = ENV['BRC_WORKSPACE'] || File.expand_path('..', File.dirname(File.expand_path(__FILE__)))
LOG = File.join(WORKSPACE, 'tests', 'demo_log.txt')
def dlog(m); File.open(LOG, 'a:UTF-8') { |f| f.puts(m) }; end
dlog "loaded"
UI.start_timer(5.0, false) do
  begin
    load File.join(WORKSPACE, 'board_round_corner.rb')
    M = StudioTools::BoardRoundCorner
    model = Sketchup.active_model
    model.start_operation('demo setup', true)
    model.entities.clear!
    g = model.entities.add_group
    g.name = '单角圆角层板 600×400×18 R80'
    f = g.entities.add_face([0, 0, 0], [600.mm, 0, 0], [600.mm, 400.mm, 0], [0, 400.mm, 0])
    f.pushpull(18.mm)
    top_mat = model.materials.add('木色-顶底'); top_mat.color = Sketchup::Color.new(205, 160, 110)
    side_mat = model.materials.add('木色-侧边'); side_mat.color = Sketchup::Color.new(160, 112, 68)
    faces = g.entities.grep(Sketchup::Face)
    faces.each { |ff| ff.material = ff.normal.z.abs > 0.9 ? top_mat : side_mat }
    model.commit_operation

    # 只倒 (0,0) 这一个角
    data = M::Extractor.extract_instance(g)
    idx = data.items.each_with_index.min_by do |item, _i|
      next Float::INFINITY unless item.type == :corner
      M::Builder.to3d(data.origin, data.u_axis, data.v_axis, item.point).distance(Geom::Point3d.new(0, 0, 0)).to_f
    end[1]
    res = M::Core.process(model, [g], radius_mm: 80, segments: 16, corner_selector: ->(_e, _d) { [idx] })
    dlog "processed=#{res.processed.inspect} skipped=#{res.skipped.inspect}"

    ro = model.rendering_options
    begin
      ro['BackgroundColor'] = Sketchup::Color.new(247, 244, 238)
      ro['DisplaySketchAxes'] = false
      ro['DrawHorizon'] = false
      ro['DrawGround'] = false
      ro['RenderMode'] = 3
    rescue => e
      dlog "ro err #{e.message}"
    end
    model.shadow_info['DisplayShadows'] = false rescue nil

    target = Geom::Point3d.new(300.mm, 200.mm, -9.mm)
    eye = Geom::Point3d.new(880.mm, -640.mm, 660.mm)
    cam = Sketchup::Camera.new(eye, target, Z_AXIS, true)
    cam.fov = 28
    model.active_view.camera = cam
    model.active_view.refresh

    UI.start_timer(2.0, false) do
      begin
        img = File.join(WORKSPACE, 'demo', 'preview.png')
        skp = File.join(WORKSPACE, 'demo', 'round_corner_demo.skp')
        ok = model.active_view.write_image(filename: img, width: 1400, height: 900, antialias: true, transparent: false)
        dlog "write_image=#{ok.inspect} exists=#{File.exist?(img)} size=#{File.size?(img).inspect}"
        saved = model.save(skp)
        dlog "save=#{saved.inspect} exists=#{File.exist?(skp)}"
      rescue Exception => e
        dlog "inner ERR #{e.class}: #{e.message}\n#{e.backtrace.first(8).join("\n")}"
      ensure
        dlog "DONE"
        Sketchup.quit
      end
    end
  rescue Exception => e
    dlog "ERR #{e.class}: #{e.message}\n#{e.backtrace.first(10).join("\n")}"
    model.abort_operation rescue nil
    Sketchup.quit
  end
end
