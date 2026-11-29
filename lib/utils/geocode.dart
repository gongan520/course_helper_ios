import 'dart:async';

import 'package:flutter_baidu_mapapi_base/flutter_baidu_mapapi_base.dart';
import 'package:flutter_baidu_mapapi_search/flutter_baidu_mapapi_search.dart';

/// 把地点名转成坐标（百度正地理编码，BD09LL）。
///
/// 学习通的定位签到只下发「指定签到地点」文本（locationText），不下发经纬度，
/// 所以用地理编码把地点名解析成坐标，再交给签到接口，用户就不用自己在地图上点。
///
/// 失败返回 null，调用方回退到手动选点。
Future<BMFCoordinate?> geocodePlace(String place) async {
  final address = place.trim();
  if (address.isEmpty) return null;

  try {
    final option = BMFGeoCodeSearchOption(address: address, city: '');
    final search = BMFGeocodeSearch();
    final completer = Completer<BMFCoordinate?>();

    search.onGetGeoCodeSearchResult(
      callback: (BMFGeoCodeSearchResult result, BMFSearchErrorCode errorCode) {
        if (completer.isCompleted) return;
        completer.complete(result.location);
      },
    );

    await search.geoCodeSearch(option);

    return await completer.future.timeout(
      const Duration(seconds: 3),
      onTimeout: () => null,
    );
  } catch (_) {
    return null;
  }
}
