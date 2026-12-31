# iCloud Photos People/Faces API (CloudKit)

# Helper function to extract the CloudKit client
def get_cloudkit_client(svc):
    """Extract the CloudKit client from pyicloud's Photos service."""
    try:
        photos = svc.photos
        # The private_client is the CloudKit client for the primary library
        return photos.private_client
    except Exception as exc:
        die(f"could not access Photos CloudKit client: {type(exc).__name__}: {exc}")

# Person details command
def cmd_person(args) -> None:
    """Show details for one person."""
    svc = get_web_service()
    client = get_cloudkit_client(svc)
    
    from pyicloud.common.cloudkit import CKQueryObject, CKQueryFilterBy, CKFVString
    
    # Query for the specific person by recordName
    filter_by = [CKQueryFilterBy(
        comparator="EQUALS",
        fieldName="recordName",
        fieldValue=CKFVString(type="STRING", value=args.person_id)
    )]
    
    query = CKQueryObject(recordType="RKPerson", filterBy=filter_by)
    
    try:
        zone_id = {"ownerName": client._base_params.get("dsZoneOwnerName", ""), "zoneName": client._base_params.get("dsZoneName", "")}
        
        response = client.query(query=query, zone_id=zone_id, results_limit=1)
        records = response.get("records", [])
        
        if not records:
            die(f"person not found: {args.person_id}")
        
        record = records[0]
        fields = record.get("fields", {})
        
        person = {
            "id": record.get("recordName"),
            "name": fields.get("displayName", {}).get("value") or fields.get("name", {}).get("value") or "(unnamed)",
            "face_count": fields.get("faceCount", {}).get("value", 0),
            "uuid": fields.get("uuid", {}).get("value"),
            "cloud_identifier": fields.get("cloudIdentifier", {}).get("value"),
            "representative_face_id": fields.get("representativeFaceId", {}).get("value"),
        }
        
        if args.json:
            emit(person, True, "")
            return
        
        print(f"Person: {person['name']}")
        print(f"  ID: {person['id']}")
        print(f"  UUID: {person['uuid']}")
        print(f"  Face count: {person['face_count']}")
        print(f"  Cloud identifier: {person['cloud_identifier']}")
        print(f"  Representative face ID: {person['representative_face_id']}")
        
    except Exception as exc:
        die(f"CloudKit query failed: {type(exc).__name__}: {exc}")

# People list command
def cmd_people(args) -> None:
    """List people from iCloud Photos using CloudKit queries."""
    svc = get_web_service()
    client = get_cloudkit_client(svc)
    
    # Query for all RKPerson records
    from pyicloud.common.cloudkit import CKQueryObject
    
    query = CKQueryObject(recordType="RKPerson")
    
    try:
        # Get the primary zone ID from the client
        zone_id = {"ownerName": client._base_params.get("dsZoneOwnerName", ""), "zoneName": client._base_params.get("dsZoneName", "")}
        
        response = client.query(
            query=query,
            zone_id=zone_id,
            results_limit=100,
        )
        
        records = response.get("records", [])
        rows = []
        for record in records:
            fields = record.get("fields", {})
            person = {
                "id": record.get("recordName"),
                "name": fields.get("displayName", {}).get("value") or fields.get("name", {}).get("value") or "(unnamed)",
                "face_count": fields.get("faceCount", {}).get("value", 0),
                "uuid": fields.get("uuid", {}).get("value"),
            }
            rows.append(person)
        
        if args.json:
            emit(rows, True, "")
            return
        
        if not rows:
            print("(no people found)")
            return
        
        print(f"{len(rows)} people found")
        for r in rows:
            print(f"  {r['id']}  {r['name']:<30}  {r['face_count']} faces")
            
    except Exception as exc:
        die(f"CloudKit query failed: {type(exc).__name__}: {exc}")

# Person photos command
def cmd_person_photos(args) -> None:
    """List photos containing a person."""
    svc = get_web_service()
    client = get_cloudkit_client(svc)
    
    from pyicloud.common.cloudkit import CKQueryObject, CKQueryFilterBy, CKFVString
    
    # Query for all RKFace records
    query_faces = CKQueryObject(recordType="RKFace")
    
    try:
        zone_id = {"ownerName": client._base_params.get("dsZoneOwnerName", ""), "zoneName": client._base_params.get("dsZoneName", "")}
        
        response = client.query(query=query_faces, zone_id=zone_id, results_limit=1000)
        records = response.get("records", [])
        
        # Build a map of person_id -> list of face records
        person_faces = {}
        for record in records:
            fields = record.get("fields", {})
            person_id = fields.get("personId", {}).get("value")
            if person_id:
                if person_id not in person_faces:
                    person_faces[person_id] = []
                person_faces[person_id].append(record)
        
        # Query for photos (RKPhotoAsset) that have faces
        query_photos = CKQueryObject(recordType="RKPhotoAsset")
        
        response = client.query(query_photos, zone_id=zone_id, results_limit=1000)
        photo_records = response.get("records", [])
        
        # Map photo assets to their faces
        photo_faces = {}
        for record in photo_records:
            fields = record.get("fields", {})
            photo_id = fields.get("id", {}).get("value")
            faces = fields.get("faces", [])
            
            if faces:
                photo_faces[photo_id] = []
                for face_info in faces:
                    face_fields = face_info.get("fields", {})
                    face_id = face_fields.get("faceId", {}).get("value")
                    if face_id and face_id in person_faces:
                        photo_faces[photo_id].append(face_id)
        
        # Now query for people and match with their faces
        query_people = CKQueryObject(recordType="RKPerson")
        
        response = client.query(query_people, zone_id=zone_id, results_limit=100)
        people_records = response.get("records", [])
        
        rows = []
        for record in people_records:
            fields = record.get("fields", {})
            person_id = record.get("recordName")
            person_name = fields.get("displayName", {}).get("value") or fields.get("name", {}).get("value") or "(unnamed)"
            face_count = fields.get("faceCount", {}).get("value", 0)
            
            # Find photos with this person's faces
            person_photo_ids = []
            if person_id in person_faces:
                for photo_id, face_ids in photo_faces.items():
                    if any(f in person_id for f in face_ids):
                        person_photo_ids.append(photo_id)
            
            person_photo_info = []
            for photo_id in person_photo_ids:
                photo_fields = photo_records[photo_id].get("fields", {})
                photo_name = photo_fields.get("name", {}).get("value") or "(unnamed)"
                photo_date = photo_fields.get("dateTaken", {}).get("value") or "(unknown date)"
                person_photo_info.append(f"  {photo_name} ({photo_date})")
            
            if person_photo_info:
                rows.append({
                    "id": person_id,
                    "name": person_name,
                    "face_count": face_count,
                    "photo_count": len(person_photo_ids),
                    "photos": person_photo_info
                })
            else:
                rows.append({
                    "id": person_id,
                    "name": person_name,
                    "face_count": face_count,
                    "photo_count": 0,
                    "photos": []
                })
        
        if args.json:
            emit(rows, True, "")
            return
        
        if not rows:
            print("(no people found)")
            return
        
        print(f"{len(rows)} people found")
        for r in rows:
            if r["photo_count"] > 0:
                print(f"  {r['id']}  {r['name']:<30}  {r['face_count']} faces, {r['photo_count']} photos")
            else:
                print(f"  {r['id']}  {r['name']:<30}  {r['face_count']} faces")
            
    except Exception as exc:
        die(f"CloudKit query failed: {type(exc).__name__}: {exc}")

# Add parser entries
sp = sub.add_parser("person", help="show details for one person")
sp.add_argument("person_id")
sp.add_argument("--json", action="store_true")

sp = sub.add_parser("person-photos", help="list photos containing a person")
sp.add_argument("person_id")
sp.add_argument("-n", "--limit", type=int, default=50)
sp.add_argument("--json", action="store_true")

EOF