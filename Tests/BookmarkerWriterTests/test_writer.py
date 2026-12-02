import hashlib
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

def new_id():
    return str(uuid.uuid4()).upper()

def folder(title, children=()):
    return {'WebBookmarkType': 'WebBookmarkTypeList', 'WebBookmarkUUID': new_id(), 'Title': title, 'Children': list(children)}

class WriterTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix='cts-writer-')
        cls.exe = Path(cls.temp.name) / 'writer'
        subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'AppKit', '-DCTS_FIXTURE', str(ROOT / 'Sources/BookmarkerWriter/main.m'), '-DCTS_FIXTURE_COMMIT', str(ROOT / 'Sources/BookmarkerWriter/Commit.m'), '-o', str(cls.exe)], check=True, capture_output=True)
        cls.verifier = Path(cls.temp.name) / 'verifier'
        subprocess.run(['clang', '-fobjc-arc', '-framework', 'Foundation', '-framework', 'AppKit', str(ROOT / 'Tests/BookmarkerWriterTests/verify_fixture.m'), '-o', str(cls.verifier)], check=True, capture_output=True)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def setUp(self):
        self.path = Path(self.temp.name) / (new_id() + '.plist')
        self.bar = folder('BookmarksBar')
        self.bar['Sync'] = {'ServerID': 'Favorites Bar', 'Data': b''}
        menu = folder('BookmarksMenu')
        menu.pop('Children')
        menu['Sync'] = {'ServerID': 'Bookmarks Menu'}
        proxy = {'WebBookmarkType':'WebBookmarkTypeProxy', 'WebBookmarkUUID':new_id(), 'Title':'History', 'WebBookmarkIdentifier':'History'}
        self.root = folder('', [self.bar, menu, proxy])
        self.root['WebBookmarkFileVersion'] = 1
        self.root['Sync'] = {'CloudKitMigrationState': 3, 'CloudKitDeviceIdentifier': new_id(), 'CloudKitDSIDAccountHash': bytes(20), 'ServerData': b'', 'FeatureTextMigrationState': 0}
        self.path.write_bytes(plistlib.dumps(self.root, fmt=plistlib.FMT_BINARY))

    def invoke(self, request):
        result = subprocess.run([self.exe], input=json.dumps(request), text=True, capture_output=True, env=dict(os.environ, CTS_FIXTURE_PATH=str(self.path)))
        try:
            response = json.loads(result.stdout)
        except json.JSONDecodeError:
            self.fail(f'writer failed to return JSON: status={result.returncode}; stderr={result.stderr}')
        self.assertEqual(result.returncode == 0, response['ok'], response)
        return response

    def snapshot(self):
        result = self.invoke({'version': 1, 'action': 'snapshot'})
        self.assertTrue(result['ok'], result)
        return result

    def apply(self, folder_id, create, owned, operations):
        return self.invoke({'version': 1, 'action': 'apply', 'expectedRevision': self.snapshot()['revision'], 'folderUUID': folder_id, 'createFolder': create, 'ownedUUIDs': owned, 'operations': operations})

    def synced(self):
        data = plistlib.loads(self.path.read_bytes())
        data['Sync'].pop('Changes', None)
        def assign_server_ids(node):
            if node.get('Title') not in ('', 'BookmarksBar', 'BookmarksMenu'):
                node.setdefault('Sync', {}).setdefault('ServerID', new_id())
            for child in node.get('Children', []):
                assign_server_ids(child)
        assign_server_ids(data)
        self.path.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))

    def test_direct_root_migration_preserves_unmanaged_bookmarks(self):
        existing = {'WebBookmarkType':'WebBookmarkTypeLeaf', 'WebBookmarkUUID':new_id(), 'URLString':'https://existing.example', 'URIDictionary':{'title':'Existing'}, 'Sync':{'ServerID':new_id()}, 'ReadingListNonSync':{'neverFetchMetadata':False}}
        migrated = {'WebBookmarkType':'WebBookmarkTypeLeaf', 'WebBookmarkUUID':new_id(), 'URLString':'https://migrated.example', 'URIDictionary':{'title':'Migrated'}, 'Sync':{'ServerID':new_id()}, 'ReadingListNonSync':{'neverFetchMetadata':False}}
        wrapper = folder('Chrome Bookmarks', [migrated])
        wrapper['Sync'] = {'ServerID':new_id()}
        self.root['Children'][0]['Children'] = [existing, wrapper]
        self.path.write_bytes(plistlib.dumps(self.root, fmt=plistlib.FMT_BINARY))
        root_id = self.bar['WebBookmarkUUID']
        before = self.snapshot()
        self.assertEqual(before['folderUUID'], root_id)
        self.assertEqual([(item['uuid'], item['parentUUID'], item['index']) for item in before['items']], [
            (existing['WebBookmarkUUID'], root_id, 0),
            (wrapper['WebBookmarkUUID'], root_id, 1),
            (migrated['WebBookmarkUUID'], wrapper['WebBookmarkUUID'], 0),
        ])
        result = self.apply(root_id, False, [wrapper['WebBookmarkUUID'], migrated['WebBookmarkUUID']], [
            {'type':'move', 'uuid':migrated['WebBookmarkUUID'], 'parentUUID':root_id, 'index':2},
            {'type':'delete', 'uuid':wrapper['WebBookmarkUUID']},
        ])
        self.assertTrue(result['ok'], result)
        committed = plistlib.loads(self.path.read_bytes())
        self.assertEqual(committed['Children'][0]['Children'][0], existing)
        self.assertEqual([item['uuid'] for item in self.snapshot()['items']], [existing['WebBookmarkUUID'], migrated['WebBookmarkUUID']])
        changes = committed['Sync']['Changes']
        self.assertTrue(any(change.get('IsMove') and change['BookmarkUUID'] == migrated['WebBookmarkUUID'] for change in changes))
        self.assertTrue(any(change['Type'] == 'Delete' and change['BookmarkUUID'] == wrapper['WebBookmarkUUID'] for change in changes))

    def test_rejects_creation_and_wrong_root_without_writing(self):
        before = self.path.read_bytes()
        root_id = self.bar['WebBookmarkUUID']
        for folder_id, create, owned, operations in [
            (root_id, True, [], []),
            (new_id(), False, [], []),
            (self.root['Children'][1]['WebBookmarkUUID'], False, [], []),
            (root_id, False, [root_id], [{'type':'delete', 'uuid':root_id}]),
            (root_id, False, [self.root['Children'][1]['WebBookmarkUUID']], [{'type':'delete', 'uuid':self.root['Children'][1]['WebBookmarkUUID']}]),
        ]:
            result = self.apply(folder_id, create, owned, operations)
            self.assertFalse(result['ok'], result)
            self.assertTrue(result['definitelyUnchanged'])
            self.assertEqual(self.path.read_bytes(), before)

    def test_rejects_invalid_favorites_root(self):
        for mutation in ('missing', 'duplicate', 'leaf', 'url'):
            data = plistlib.loads(plistlib.dumps(self.root))
            if mutation == 'missing':
                data['Children'].pop(0)
            elif mutation == 'duplicate':
                data['Children'].append(folder('BookmarksBar'))
            elif mutation == 'leaf':
                data['Children'][0]['WebBookmarkType'] = 'WebBookmarkTypeLeaf'
            else:
                data['Children'][0]['URLString'] = 'https://example.com'
            self.path.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))
            before = self.path.read_bytes()
            result = self.invoke({'version':1, 'action':'snapshot'})
            self.assertFalse(result['ok'], (mutation, result))
            self.assertEqual(self.path.read_bytes(), before)

    def test_crud_and_move(self):
        folder_id = self.bar['WebBookmarkUUID']
        first, second, leaf = (new_id() for _ in range(3))
        operations = [
            {'type': 'create', 'uuid': first, 'parentUUID': folder_id, 'index': 0, 'kind': 'folder', 'title': 'First', 'url': None},
            {'type': 'create', 'uuid': second, 'parentUUID': folder_id, 'index': 1, 'kind': 'folder', 'title': 'Second', 'url': None},
            {'type': 'create', 'uuid': leaf, 'parentUUID': first, 'index': 0, 'kind': 'bookmark', 'title': 'Old', 'url': 'https://example.com/old'},
        ]
        owned = [first, second, leaf]
        result = self.apply(folder_id, False, owned, operations)
        self.assertTrue(result['ok'], result)
        self.assertEqual(result['revision'], hashlib.sha256(self.path.read_bytes()).hexdigest())
        committed = plistlib.loads(self.path.read_bytes())
        self.assertEqual(committed['WebBookmarkUUID'], self.root['WebBookmarkUUID'])
        self.assertEqual(committed['Sync']['CloudKitDeviceIdentifier'], self.root['Sync']['CloudKitDeviceIdentifier'])
        self.assertEqual(committed['Children'][2], self.root['Children'][2])
        self.synced()
        result = self.apply(folder_id, False, owned, [
            {'type': 'update', 'uuid': leaf, 'title': 'New', 'url': 'https://example.com/new'},
            {'type': 'move', 'uuid': leaf, 'parentUUID': second, 'index': 0},
        ])
        self.assertTrue(result['ok'], result)
        orders = plistlib.loads(self.path.read_bytes())['Sync']['Changes']
        self.assertNotIn('Delete', [order['Type'] for order in orders])
        self.assertTrue(any(order.get('IsMove') for order in orders))
        item = next(x for x in self.snapshot()['items'] if x['uuid'] == leaf)
        self.assertEqual((item['parentUUID'], item['title'], item['url']), (second, 'New', 'https://example.com/new'))
        self.synced()
        result = self.apply(folder_id, False, owned, [{'type': 'delete', 'uuid': leaf}, {'type': 'delete', 'uuid': second}])
        self.assertTrue(result['ok'], result)
        self.assertEqual([x['uuid'] for x in self.snapshot()['items']], [first])

    def test_reorder_and_unmanaged_children(self):
        folder_id = self.bar['WebBookmarkUUID']
        one, two = new_id(), new_id()
        owned = [one, two]
        ops = [{'type':'create', 'uuid':item, 'parentUUID':folder_id, 'index':i, 'kind':'bookmark', 'title':str(i), 'url':'https://example.com'} for i, item in enumerate(owned)]
        result = self.apply(folder_id, False, owned, ops)
        self.assertTrue(result['ok'], result)
        self.synced()
        result = self.apply(folder_id, False, owned, [{'type':'move', 'uuid':one, 'parentUUID':folder_id, 'index':1}])
        self.assertTrue(result['ok'], result)
        self.assertEqual([x['uuid'] for x in self.snapshot()['items']], [two, one])
        self.synced()
        before = self.path.read_bytes()
        result = self.apply(folder_id, False, [one], [{'type':'delete', 'uuid':two}])
        self.assertFalse(result['ok'])
        self.assertEqual(self.path.read_bytes(), before)

    def test_cycles_collisions_and_unmanaged_descendants(self):
        folder_id = self.bar['WebBookmarkUUID']
        owned_folder, leaf, unmanaged, other_folder = (new_id() for _ in range(4))
        owned = [owned_folder, leaf, other_folder]
        ops = [
            {'type':'create', 'uuid':owned_folder, 'parentUUID':folder_id, 'index':0, 'kind':'folder', 'title':'Owned', 'url':None},
            {'type':'create', 'uuid':leaf, 'parentUUID':owned_folder, 'index':0, 'kind':'bookmark', 'title':'Owned item', 'url':'https://example.com'},
            {'type':'create', 'uuid':other_folder, 'parentUUID':folder_id, 'index':1, 'kind':'folder', 'title':'Other', 'url':None},
        ]
        result = self.apply(folder_id, False, owned, ops)
        self.assertTrue(result['ok'], result)
        self.synced()
        data = plistlib.loads(self.path.read_bytes())
        managed = data['Children'][0]['Children'][0]
        managed['Children'].append({'WebBookmarkType':'WebBookmarkTypeLeaf', 'WebBookmarkUUID':unmanaged, 'URLString':'https://other.example', 'URIDictionary':{'title':'Unmanaged'}, 'ReadingListNonSync':{'neverFetchMetadata':False}, 'Sync':{'ServerID':new_id()}})
        self.path.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))
        before = self.path.read_bytes()
        cases = [
            [{'type':'delete', 'uuid':owned_folder}],
            [{'type':'move', 'uuid':owned_folder, 'parentUUID':owned_folder, 'index':0}],
            [{'type':'create', 'uuid':unmanaged, 'parentUUID':folder_id, 'index':0, 'kind':'folder', 'title':'Collision', 'url':None}],
            [{'type':'delete', 'uuid':leaf}, {'type':'create', 'uuid':leaf, 'parentUUID':folder_id, 'index':0, 'kind':'bookmark', 'title':'Reuse', 'url':'https://example.com'}],
        ]
        result = self.apply(folder_id, False, owned, [{'type':'move', 'uuid':owned_folder, 'parentUUID':other_folder, 'index':0}])
        self.assertFalse(result['ok'], result)
        self.assertEqual(self.path.read_bytes(), before)
        for ops in cases:
            result = self.apply(folder_id, False, owned + [unmanaged], ops)
            self.assertFalse(result['ok'], result)
            self.assertEqual(self.path.read_bytes(), before)

        result = self.apply(folder_id, False, owned, [{'type':'move', 'uuid':owned_folder, 'parentUUID':folder_id, 'index':1}])
        self.assertTrue(result['ok'], result)
        reordered = plistlib.loads(self.path.read_bytes())['Children'][0]['Children']
        self.assertEqual(reordered[1]['WebBookmarkUUID'], owned_folder)
        self.assertEqual(reordered[1]['Children'], managed['Children'])

    def test_pending_order_survives_independent_write_and_blocks_overlap(self):
        root = self.bar['WebBookmarkUUID']
        one, two = new_id(), new_id()
        def create(identifier, index):
            return {'type':'create', 'uuid':identifier, 'parentUUID':root, 'index':index, 'kind':'bookmark', 'title':'Original', 'url':'https://example.test'}
        self.assertTrue(self.apply(root, False, [one], [create(one, 0)])['ok'])
        self.synced()
        edit = {'type':'update', 'uuid':one, 'title':'Edited', 'url':'https://example.test'}
        self.assertTrue(self.apply(root, False, [one], [edit])['ok'])
        pending = plistlib.loads(self.path.read_bytes())['Sync']['Changes']
        self.assertEqual([order['Type'] for order in pending], ['Modify'])
        result = self.apply(root, False, [two], [create(two, 1)])
        self.assertTrue(result['ok'], result)
        orders = plistlib.loads(self.path.read_bytes())['Sync']['Changes']
        self.assertEqual(orders[:len(pending)], pending)
        appended = orders[len(pending):]
        self.assertEqual({order['BookmarkUUID'] for order in appended}, {two})
        self.assertIn('Add', [order['Type'] for order in appended])
        before = self.path.read_bytes()
        result = self.apply(root, False, [one], [dict(edit, title='Second edit')])
        self.assertFalse(result['ok'])
        self.assertTrue(result['definitelyUnchanged'])
        self.assertEqual(self.path.read_bytes(), before)

    def test_rejects_invalid_change_orders_and_metadata(self):
        folder_id, leaf = self.bar['WebBookmarkUUID'], new_id()
        result = self.apply(folder_id, False, [leaf], [{'type':'create', 'uuid':leaf, 'parentUUID':folder_id, 'index':0, 'kind':'bookmark', 'title':'Item', 'url':'https://example.com'}])
        self.assertTrue(result['ok'], result)
        self.synced()
        unrelated = new_id()
        add = {'type':'create', 'uuid':unrelated, 'parentUUID':folder_id, 'index':1, 'kind':'bookmark', 'title':'Other', 'url':'https://other.example'}
        self.assertTrue(self.apply(folder_id, False, [unrelated], [add])['ok'])
        self.synced()
        edit = {'type':'update', 'uuid':unrelated, 'title':'Edited', 'url':add['url']}
        self.assertTrue(self.apply(folder_id, False, [unrelated], [edit])['ok'])
        original = self.path.with_name(new_id() + '.plist')
        original.write_bytes(self.path.read_bytes())
        result = self.apply(folder_id, False, [leaf], [{'type':'delete', 'uuid':leaf}])
        self.assertTrue(result['ok'], result)
        for mode in ('valid', 'drop-pending', 'replace-pending', 'wrong-server', 'missing-delete', 'metadata-type'):
            check = subprocess.run([self.verifier, original, self.path, leaf, mode], capture_output=True, text=True)
            self.assertEqual(check.returncode == 0, mode == 'valid', (mode, check.stderr))

    def test_rejects_folder_with_url_in_snapshot(self):
        data = plistlib.loads(self.path.read_bytes())
        invalid = folder('Chrome Bookmarks', [folder('Invalid')])
        invalid['Children'][0]['URLString'] = 'https://example.com'
        data['Children'][0]['Children'].append(invalid)
        self.path.write_bytes(plistlib.dumps(data, fmt=plistlib.FMT_BINARY))
        before = self.path.read_bytes()
        self.assertFalse(self.invoke({'version':1, 'action':'snapshot'})['ok'])
        self.assertEqual(self.path.read_bytes(), before)

    def test_rejects_conflicts_without_writing(self):
        folder_id, leaf = self.bar['WebBookmarkUUID'], new_id()
        result = self.apply(folder_id, False, [leaf], [{'type':'create', 'uuid':leaf, 'parentUUID':folder_id, 'index':0, 'kind':'bookmark', 'title':'A', 'url':'https://example.com'}])
        self.assertTrue(result['ok'], result)
        self.synced()
        before = self.path.read_bytes()
        bad = self.invoke({'version':1, 'action':'apply', 'expectedRevision':'stale', 'folderUUID':folder_id, 'createFolder':False, 'ownedUUIDs':[leaf], 'operations':[{'type':'delete', 'uuid':leaf}]})
        self.assertFalse(bad['ok'])
        self.assertEqual(before, self.path.read_bytes())
        bad = self.apply(folder_id, False, [], [{'type':'delete', 'uuid':leaf}])
        self.assertFalse(bad['ok'])
        self.assertEqual(before, self.path.read_bytes())

if __name__ == '__main__':
    unittest.main()
