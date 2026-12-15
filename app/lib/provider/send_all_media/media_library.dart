import 'package:refena_flutter/refena_flutter.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

final mediaLibraryProvider = Provider<MediaLibrary>((ref) => PhotoManagerMediaLibrary());

/// Thrown when the app may not read the photos and videos.
class MediaPermissionException implements Exception {
  const MediaPermissionException();

  @override
  String toString() => 'ไม่ได้รับสิทธิ์เข้าถึงรูปและวิดีโอ';
}

/// All photos and videos on the device, oldest first.
abstract class MediaLibrary {
  /// Whether the user granted access to selected media only (the last [loadAll] sees only those).
  bool get lastLoadWasLimited;

  Future<List<AssetEntity>> loadAll();
}

class PhotoManagerMediaLibrary implements MediaLibrary {
  static const _pageSize = 500;

  bool _limited = false;

  @override
  bool get lastLoadWasLimited => _limited;

  @override
  Future<List<AssetEntity>> loadAll() async {
    final permission = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.common,
          mediaLocation: true,
        ),
      ),
    );
    if (!permission.hasAccess) {
      throw const MediaPermissionException();
    }
    _limited = permission == PermissionState.limited;

    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      onlyAll: true,
      filterOption: FilterOptionGroup(
        orders: [const OrderOption(type: OrderOptionType.createDate, asc: true)],
      ),
    );
    if (paths.isEmpty) {
      return [];
    }

    final all = paths.first;
    final count = await all.assetCountAsync;
    final seen = <String>{};
    final result = <AssetEntity>[];
    for (var page = 0; page * _pageSize < count; page++) {
      final assets = await all.getAssetListPaged(page: page, size: _pageSize);
      for (final asset in assets) {
        if (seen.add(asset.id)) {
          result.add(asset);
        }
      }
    }
    return result;
  }
}
