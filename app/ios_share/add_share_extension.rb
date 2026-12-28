#!/usr/bin/env ruby
# frozen_string_literal: true
#
# 把 ShareExtension（分享扩展）注入到 Flutter 生成的 iOS 工程。
# 由 CI 在 macOS runner 上执行（那里有 xcodeproj gem，CocoaPods 的依赖）。
#
# 用法： ruby add_share_extension.rb <ios_gen目录> <app_group_id>
#   ios_gen 是 flutter create 生成的工程目录（含 ios/Runner.xcodeproj）
#
# 做的事：
#   1) 给 Runner（主 App）加 App Group capability（entitlements）
#   2) 新建 ShareExtension target（app-extension），加入 swift 源文件 + Info.plist
#   3) Runner 依赖 ShareExtension（先构建扩展）+ Embed Foundation Extension（拷进 PlugIns）
#   4) 修复 Xcode 15 的 "Raw dependency cycle trace"（flutter/flutter#135056）：
#      A) 清空 "Thin Binary" Run Script 的 inputPaths（切断对 Info.plist 的依赖边）
#      B) 把 "Embed Foundation Extensions" 移到所有 Run Script 之前

require 'xcodeproj'

proj_dir = ARGV[0] || File.join(Dir.pwd, 'ios')
app_group = ARGV[1] || 'group.com.example.phone_bridge'
xcodeproj_path = File.join(proj_dir, 'Runner.xcodeproj')

unless File.exist?(xcodeproj_path)
  abort "找不到 #{xcodeproj_path}"
end

project = Xcodeproj::Project.open(xcodeproj_path)
runner_target = project.targets.find { |t| t.name == 'Runner' }
abort '找不到 Runner target' unless runner_target

main_bundle_id = runner_target.build_configurations.first.build_settings['PRODUCT_BUNDLE_IDENTIFIER']
abort '拿不到 Runner 的 bundle id' unless main_bundle_id
ext_bundle_id = "#{main_bundle_id}.ShareExtension"
puts "主 App bundle: #{main_bundle_id}"
puts "扩展 bundle:  #{ext_bundle_id}"

# ---- 已存在就不重复创建 target（幂等） ----
unless project.targets.any? { |t| t.name == 'ShareExtension' }
  # 1) 新建 target
  ext_target = project.new_target(:app_extension, 'ShareExtension', :ios, '14.0')

  # 2) 添加源文件
  group = project.main_group.new_group('ShareExtension', 'ShareExtension')
  swift_file = group.new_reference('ShareViewController.swift')
  info_plist = group.new_reference('Info.plist')
  ext_target.add_file_references([swift_file])
  ext_target.build_configurations.each do |config|
    config.build_settings['INFOPLIST_FILE'] = 'ShareExtension/Info.plist'
    config.build_settings['PRODUCT_BUNDLE_IDENTIFIER'] = ext_bundle_id
    config.build_settings['PRODUCT_NAME'] = '$(TARGET_NAME)'
    config.build_settings['SWIFT_VERSION'] = '5.0'
    config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '14.0'
    config.build_settings['TARGETED_DEVICE_FAMILY'] = '1,2'
    config.build_settings['CODE_SIGN_STYLE'] = 'Automatic'
    config.build_settings['GENERATE_INFOPLIST_FILE'] = 'NO'
    # App Group（扩展与主 App 共享设置）
    config.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'ShareExtension/ShareExtension.entitlements'
  end

  # 3) Runner 依赖 ShareExtension（保证先构建扩展，再嵌入）。
  #    注意：这是标准的单向依赖（Runner→扩展），不是循环来源；之前误判删掉了它。
  runner_target.add_dependency(ext_target)

  # 4) Embed Foundation Extensions：把 .appex 拷进 Runner.app/PlugIns
  embed_phase = runner_target.build_phases.find { |p| p.respond_to?(:name) && p.name == 'Embed Foundation Extensions' }
  unless embed_phase
    embed_phase = runner_target.new_copy_files_build_phase('Embed Foundation Extensions')
    embed_phase.dst_subfolder_spec = '13' # PlugIns
  end
  unless embed_phase.files_references.include?(ext_target.product_reference)
    embed_phase.add_file_reference(ext_target.product_reference)
  end

  # 5) Runner 的 entitlements 加 App Group
  ent_path = File.join(proj_dir, 'Runner', 'Runner.entitlements')
  unless File.exist?(ent_path)
    File.write(ent_path, <<~PLIST)
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>com.apple.security.application-groups</key>
        <array>
          <string>#{app_group}</string>
        </array>
      </dict>
      </plist>
    PLIST
    group_runner = project.main_group['Runner']
    group_runner.new_reference('Runner.entitlements')
  end
  runner_target.build_configurations.each do |config|
    config.build_settings['CODE_SIGN_ENTITLEMENTS'] = 'Runner/Runner.entitlements'
  end

  puts '已创建 ShareExtension target 并注入 Runner'
end

# ============================================================================
# 关键修复：Xcode 15 的 "Cycle inside Runner" / "Raw dependency cycle trace"
# 根因（flutter/flutter#135056）：Embed Foundation Extensions 排在 "Thin Binary"
# （Run Script）之后，而 Thin Binary 的 inputPaths 声明了对 Info.plist 的依赖，
# 二者与 ExtractAppIntentsMetadata 一起形成环。官方两种 workaround 都做，双保险。
# ============================================================================

# 修复 A：清空 "Thin Binary" Run Script 的 input/output paths，切断 Info.plist 依赖边。
runner_target.build_phases.each do |ph|
  next unless ph.is_a?(Xcodeproj::Project::Object::PBXShellScriptBuildPhase)

  name = ph.respond_to?(:name) ? ph.name.to_s : ''
  script = ph.respond_to?(:shell_script) ? ph.shell_script.to_s : ''
  is_thin = name == 'Thin Binary' || (script.include?('xcode_backend.sh') && script.include?('thin'))

  next unless is_thin

  ph.input_paths = []
  ph.output_paths = []
  puts "已清空 Thin Binary 的 input/output paths（切断 Info.plist 依赖边）"
end

# 修复 B：把 "Embed Foundation Extensions" 移到所有 Run Script 之前。
embed_phase = runner_target.build_phases.find { |p| p.respond_to?(:name) && p.name == 'Embed Foundation Extensions' }
if embed_phase
  phases = runner_target.build_phases
  phases.delete(embed_phase)
  idx = phases.index { |p| p.is_a?(Xcodeproj::Project::Object::PBXShellScriptBuildPhase) }
  if idx
    phases.insert(idx, embed_phase)
  else
    phases.unshift(embed_phase)
  end
  puts '已把 Embed Foundation Extensions 移到所有 Run Script 之前'
end

project.save
puts 'done'
