import AppKit
import MotifCore
import Observation

@MainActor @Observable
final class ThreeMonitor {
    struct Navigation: Codable, Equatable {
        var yaw = 0.0, pitch = 0.0, panX = 0.0, panY = 0.0, zoom = 0.0
    }
    struct View: Codable {
        var camera: String
        var serial: Int
        let world, projection: [Double]
        let near, far, distance: Double
        let orthographic: Bool
        var navigation = Navigation()
    }

    private static let preference = "MotifCode.automaticCameraAttachment"
    private var defaults = UserDefaults.standard
    private(set) var automatic = true
    private(set) var needsConfirmation = false
    private(set) var scene: String?
    private(set) var camera: ThreeObject?
    private(set) var warning: String?
    private(set) var preview: NSImage?
    private(set) var independent: View?
    var navigation: Navigation { independent?.navigation ?? Navigation() }
    var attached: Bool { camera != nil && independent == nil }
    @ObservationIgnored private(set) var pending: Task<Void,Never>?
    @ObservationIgnored var render: ((View) async throws -> NSImage)?
    @ObservationIgnored private var generation = 0
    private var focus: [Double]?

    init() { loadPreference(from: .standard) }

    func loadPreference(from defaults: UserDefaults) {
        self.defaults = defaults
        automatic = (defaults.object(forKey: Self.preference) as? Bool) ?? true
    }

    func requestAutomatic(_ value: Bool) {
        if value {
            needsConfirmation = false
            automatic = true
            defaults.set(true, forKey: Self.preference)
        } else if automatic {
            needsConfirmation = true
        }
    }

    func confirmDisable(_ confirmed: Bool) {
        guard needsConfirmation else { return }
        needsConfirmation = false
        if confirmed {
            automatic = false
            defaults.set(false, forKey: Self.preference)
        }
    }

    func presentedCamera(for layer: MotifLayer?, among layers: [MotifLayer]) -> MotifLayer? {
        let instance = layer?.three ?? layer?.children.first(where: { $0.three?.kind == "Scene" })?.three
        guard let instance, let source = instance.sceneSource, let renderer = instance.renderer,
              instance.warning == nil, layer?.cameraWarning == nil else { return nil }
        var pending = layers
        while let candidate = pending.popLast() {
            if let lens = candidate.three, lens.sceneSource == source && lens.renderer == renderer, lens.camera,
               lens.warning == nil, lens.projection?.count == 16, lens.world.count == 16 { return candidate }
            pending += candidate.children
        }
        return nil
    }

    func select(_ layer: MotifLayer?, among layers: [MotifLayer]) {
        let instance = layer?.three ?? layer?.children.first(where: { $0.three?.kind == "Scene" })?.three
        guard let instance, let source = instance.sceneSource, let renderer = instance.renderer,
              instance.warning == nil, layer?.cameraWarning == nil else {
            attach()
            scene = nil
            camera = nil
            warning = layer?.cameraWarning ?? instance?.warning
            return
        }
        if let lens = presentedCamera(for: layer, among: layers)?.three {
            let target = renderer + "/" + source
            let entering = scene != target
            let changed = camera?.serial != lens.serial || camera?.token != lens.token
            scene = target
            camera = lens
            focus = instance.world
            if entering {
                attach()
                if !automatic { detach() }
            } else if changed, var view = independent, let serial = lens.serial {
                view.serial = serial
                view.camera = lens.token
                request(view)
            }
            return
        }
        attach()
        scene = nil
        camera = nil
        warning = "无法确认此时呈现的作品摄影机，已保留合成画面"
    }

    func attach() {
        generation += 1
        pending?.cancel()
        pending = nil
        independent = nil
        preview = nil
        warning = nil
    }

    func detach() {
        guard let camera, let serial = camera.serial, let projection = camera.projection,
              let near = camera.values["near"], let far = camera.values["far"] else { return }
        let origin = camera.world
        var distance = 0.0
        if let target = focus, target.count == 16 {
            for i in 12..<15 { distance += pow(target[i] - origin[i],2) }
        }
        request(View(camera:camera.token,serial:serial,world:origin,projection:projection,
                     near:near,far:far,distance:distance > 1e-6 ? distance.squareRoot() : max(1,near * 10),
                     orthographic:camera.kind == "OrthographicCamera"))
    }

    func navigate(yaw: Double, pitch: Double, panX: Double, panY: Double, zoom: Double) {
        guard var view = independent, [yaw,pitch,panX,panY,zoom].allSatisfy(\.isFinite) else { return }
        view.navigation.yaw += yaw
        view.navigation.pitch = min(1.56,max(-1.56,view.navigation.pitch + pitch))
        view.navigation.panX += panX
        view.navigation.panY += panY
        view.navigation.zoom = min(5,max(-5,view.navigation.zoom + zoom))
        request(view)
    }

    func refresh() {
        if let view = independent { request(view) }
    }

    private func request(_ view: View) {
        guard let render else { warning = "观察视口未就绪"; return }
        warning = nil
        generation += 1
        independent = view
        // WK calls already submitted cannot be withdrawn. Keep at most one
        // in flight and render the latest requested pose on its return.
        guard pending == nil else { return }
        pending = Task { [weak self] in
            while let self, !Task.isCancelled, let latest = independent {
                let stamp = generation
                do {
                    let image = try await render(latest)
                    guard !Task.isCancelled else { return }
                    guard stamp == generation else { continue }
                    preview = image
                } catch {
                    guard !Task.isCancelled else { return }
                    guard stamp == generation else { continue }
                    independent = nil
                    preview = nil
                    warning = error.localizedDescription
                }
                pending = nil
                return
            }
        }
    }
}
