#if ANDROID_GEEK
import MapKit
import SwiftUI

// GeekMapPicker — 虚拟定位地图选点（Reloc 式形态：
// 点选/拖动定坐标、显示坐标、确认生效）。
// 瓦片 = Apple 地图（MapKit，在线加载）；离线时地图
// 空白但中心坐标仍可拖动微调，手动填经纬度作降级。
struct GeekMapPickerView: View {
    @ObservedObject private var language = LanguageStore.shared
    @Environment(\.dismiss) private var dismiss
    @State private var center: CLLocationCoordinate2D
    var onConfirm: (Double, Double) -> Void

    init(lat: Double, lng: Double,
         onConfirm: @escaping (Double, Double) -> Void) {
        _center = State(initialValue: CLLocationCoordinate2D(
            latitude: lat, longitude: lng))
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationStack {
            ZStack {
                MapViewRepresentable(center: $center)
                    .ignoresSafeArea(edges: .bottom)
                // 中心针：拖动地图或点选移动中心即改坐标。
                Image(systemName: "mappin")
                    .font(.system(size: 30, weight: .semibold))
                    .foregroundStyle(.red)
                    .shadow(radius: 3)
                    .offset(y: -15)
                    .allowsHitTesting(false)
                VStack {
                    Spacer()
                    Text(String(format: "%.6f, %.6f",
                                center.latitude,
                                center.longitude))
                        .font(.footnote.monospaced())
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.regularMaterial,
                                    in: Capsule())
                        .padding(.bottom, 18)
                }
            }
            .navigationTitle(T("地图选点"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(T("取消")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(T("确认")) {
                        NSLog("apkcontainer loc: pick lat=%.6f lng=%.6f src=0a894934",
                              center.latitude,
                              center.longitude)
                        onConfirm(center.latitude,
                                  center.longitude)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }
}

private struct MapViewRepresentable: UIViewRepresentable {
    @Binding var center: CLLocationCoordinate2D

    func makeCoordinator() -> Coordinator {
        Coordinator(center: $center)
    }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.setRegion(MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(latitudeDelta: 0.05,
                                   longitudeDelta: 0.05)),
            animated: false)
        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.tapped(_:)))
        map.addGestureRecognizer(tap)
        context.coordinator.map = map
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {}

    final class Coordinator: NSObject, MKMapViewDelegate {
        @Binding var center: CLLocationCoordinate2D
        weak var map: MKMapView?

        init(center: Binding<CLLocationCoordinate2D>) {
            _center = center
        }

        func mapView(_ mapView: MKMapView,
                     regionDidChangeAnimated animated: Bool) {
            center = mapView.centerCoordinate
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let map else { return }
            let point = gesture.location(in: map)
            let coord = map.convert(point,
                                    toCoordinateFrom: map)
            map.setCenter(coord, animated: true)
            center = coord
        }
    }
}
#endif
