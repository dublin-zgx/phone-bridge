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
#   3) 让它依赖 Runner 的嵌入（Embed Foundation Extension）
#   4) 把 ShareExtension 的 bundle id 设成 <主bundle>.ShareExtension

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

# 已存在就不重复加
if project.targets.any? { |t| t.name == 'ShareExtension' }
  puts 'ShareExtension target 已存在，跳过创建'
else
  # 1) 新建 target
  ext_target = project.new_target(:app_extension, 'ShareExtension', :ios, '14.0')

  # 2) 添加源文件
  group = project.main_group.new_group('ShareExtension', 'ShareExtension')
  swift_file = group.new_reference('ShareViewController.swift')
  info_plist = group.new_reference('Info.plist')
  ext_target.add_file_references([swift_file])
  # Info.plist 不加入编译，但要让 target 知道路径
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

  # 3) 让 Runner 嵌入这个 extension。
  #   注意：**只加「拷贝到 PlugIns」这个 build phase，不用 add_dependency** ——
  #   add_dependency 会与嵌入 phase 形成 Xcode 的循环依赖（Raw dependency cycle trace），构建直接失败。
  embed_phase = runner_target.build_phases.find { |p| p.respond_to?(:name) && p.name == 'Embed Foundation Extensions' }
  unless embed_phase
    embed_phase = runner_target.new_copy_files_build_phase('Embed Foundation Extensions')
    embed_phase.dst_subfolder_spec = '13' # PlugIns
  end
  # 避免重复添加同一引用（重跑脚本时不至于加两次）
  unless embed_phase.files_references.include?(ext_target.product_reference)
    embed_phase.add_file_reference(ext_target.product_reference)
  end

  # 4) Runner 的 entitlements 加 App Group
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

  project.save
  puts '已创建 ShareExtension target 并注入 Runner'
end

# 5) 扩展的 entitlements 文件（内容固定，先写好）
ext_ent = File.join(proj_dir, 'ShareExtension', 'ShareExtension.entitlements')
File.write(ext_ent, <<~PLIST)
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
puts 'done'
