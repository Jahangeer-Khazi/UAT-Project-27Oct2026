/**
 * @description  Backend of the "Generate Documents" quick action (LWC newLoanDocusignDocs).
 *               getDocumentsForSigning / getEnvelopeDocumentContent (used by Generate Documents): while the Case's
 *               latest DocuSign envelope is Sent or Delivered (not signed yet), the envelope's documents read from
 *               DocuSign (one read-only call per list or document), so staff can print them for a customer who signs
 *               by hand at the branch. Nothing changes in DocuSign. logDocumentsDownloaded: one
 *               Customer_Pages_Audit_Trail__c record (User Action = Downloaded) per downloaded document.
 *               getSignedDocuments / getSignedFileContent (no longer used by an LWC, kept for reference): the
 *               documents the customer has SIGNED, i.e. the PDF
 *               files that DocuSign wrote back to the Case after the Case's latest sent envelope was completed.
 *               They are the Case files whose title matches Label.Loans_DocuSignFilesKeywords (the same rule
 *               ContentDocumentLinkTriggerHandler uses for the DocuSign Documents tab). No DocuSign call is made:
 *               Preview and Download open the Case file itself.
 *               getEnvelopeDocuments / getDocumentFile (no longer used by the LWC, kept for reference): list the
 *               documents of the latest full-pack envelope in DocuSign and return ONE of them as a temporary,
 *               private PDF file that DocuSignPackCleanupJob deletes after FILE_CLEANUP_DELAY_MINUTES.
 *               Requires the Docusign_eSign Named Credential (permission set "Named Credentials For Docusing Demo").
 */
public without sharing class DocuSignDocumentViewerController {

    public static final String FILE_TITLE_PREFIX = 'Loan Pack Document - ';
    // Long enough for the user to read the preview; 0-10 allowed by System.enqueueJob.
    public static final Integer FILE_CLEANUP_DELAY_MINUTES = 10;
    private static final Set<String> SENT_STATUSES = new Set<String>{ 'Sent', 'Delivered', 'Completed' };
    // DocuSign's document id and our display name for the Certificate of Completion
    public static final String CERTIFICATE_DOCUMENT_ID = 'certificate';
    public static final String CERTIFICATE_NAME = 'Certificate of Completion';
    // DocuSign status of an envelope the customer has finished signing
    public static final String SIGNED_STATUS = 'Completed';
    // Order of the signed files: envelope documents (0, 1, 2, ...), then other files, then the certificate
    private static final Integer NOT_IN_ENVELOPE_POSITION = 100000;
    private static final Integer CERTIFICATE_POSITION = 100001;
    private static final String CERTIFICATE_FILE_KEYWORD = 'certificateofcompletion';
    // Files of one signing reach CRM within a few minutes; an older copy of the same document is from an earlier signing
    private static final Integer SAME_SIGNING_MINUTES = 10;
    // Largest file getSignedFileContent returns: the file plus its base64 text must fit in the 6 MB Apex heap
    @TestVisible
    private static final Integer MAX_COMBINED_FILE_BYTES = 2400000;
    // Envelope statuses for which Generate Documents lists the documents for signing by hand (not signed yet)
    private static final Set<String> FOR_SIGNING_STATUSES = new Set<String>{ 'Sent', 'Delivered' };
    // Download audit (Customer_Pages_Audit_Trail__c): Case Type when the Case has none, most files in one call
    private static final String LOAN_CASE_TYPE = 'New Loan / Finance Application';
    private static final Integer MAX_AUDIT_FILES = 200;
    // Same Page Name as the Case audit in StandardTabsAuditTrackController (restricted picklist value)
    private static final String AUDIT_PAGE_NAME = 'Specific Case Detail';

    /**
     * @description  For Generate Documents: the documents of the Case's latest SENT / DELIVERED / COMPLETED envelope:
     *               - none                -> hasEnvelope false (nothing was sent to the customer yet);
     *               - Completed           -> forSigning false, no documents (the customer has already signed);
     *               - Sent or Delivered   -> forSigning true, with the envelope's documents in DocuSign's order
     *                                        (no Certificate of Completion: it exists only once signed).
     *               sentOn is when the envelope was sent from Salesforce (the envelope status record's CreatedDate).
     * @return       hasEnvelope, envelopeId, status, sentOn, forSigning, caseNumber, documents [{ documentId, name }].
     **/
    @AuraEnabled
    public static Map<String, Object> getDocumentsForSigning(Id recordId) {
        List<Case> cases = [SELECT CaseNumber FROM Case WHERE Id = :recordId LIMIT 1];
        Map<String, Object> result = new Map<String, Object>{
            'hasEnvelope' => false, 'envelopeId' => null, 'status' => null, 'sentOn' => null, 'forSigning' => false,
            'caseNumber' => cases.isEmpty() ? null : cases[0].CaseNumber,
            'documents' => new List<Map<String, Object>>()
        };
        List<dfsle__EnvelopeStatus__c> latest = [
            SELECT dfsle__DocuSignId__c, dfsle__Status__c, CreatedDate
            FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__Status__c IN :SENT_STATUSES
              AND dfsle__DocuSignId__c != null
            ORDER BY CreatedDate DESC
            LIMIT 1
        ];
        if (latest.isEmpty()) {
            return result;
        }
        String envelopeId = latest[0].dfsle__DocuSignId__c;
        result.put('hasEnvelope', true);
        result.put('envelopeId', envelopeId);
        result.put('status', latest[0].dfsle__Status__c);
        result.put('sentOn', latest[0].CreatedDate);
        if (!FOR_SIGNING_STATUSES.contains(latest[0].dfsle__Status__c)) {
            return result;
        }
        result.put('forSigning', true);

        HttpResponse res;
        try {
            res = callDocuSign(envelopeId, '/documents');
        } catch (Exception e) {
            throw newAuraException('DocuSign could not be reached to list the documents. Please try again in a moment. ('
                + e.getMessage() + ')');
        }
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while listing the documents: ' + res.getBody());
        }
        List<Map<String, Object>> documents = new List<Map<String, Object>>();
        List<Object> envelopeDocuments = (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody()))
            .get('envelopeDocuments');
        for (Object o : (envelopeDocuments == null ? new List<Object>() : envelopeDocuments)) {
            Map<String, Object> d = (Map<String, Object>) o;
            if ((String) d.get('type') == 'content') {
                documents.add(new Map<String, Object>{
                    'documentId' => (String) d.get('documentId'),
                    'name'       => stripPdfExtension((String) d.get('name'))
                });
            }
        }
        result.put('documents', documents);
        return result;
    }

    /**
     * @description  For Generate Documents (Preview, Download, Preview All, Download All): the content (base64) of
     *               ONE document of the Case's envelope that is waiting for signing, read from DocuSign. One document
     *               per call keeps each call within the 6 MB Apex heap. Only numeric document ids of a Sent / Delivered
     *               envelope of this Case are accepted.
     * @return       The document's PDF content as base64.
     **/
    @AuraEnabled
    public static String getEnvelopeDocumentContent(Id recordId, String envelopeId, String documentId) {
        if (String.isBlank(documentId) || !Pattern.matches('[0-9]{1,6}', documentId)) {
            throw newAuraException('Invalid document.');
        }
        Integer owned = [
            SELECT COUNT() FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__DocuSignId__c = :envelopeId
              AND dfsle__Status__c IN :FOR_SIGNING_STATUSES
        ];
        if (owned == 0) {
            throw newAuraException('This DocuSign envelope is not on this Case or is no longer waiting for signing. '
                + 'Close the window and open Generate Documents again.');
        }
        HttpResponse res;
        try {
            res = callDocuSign(envelopeId, '/documents/' + documentId);
        } catch (Exception e) {
            throw newAuraException('DocuSign could not return the document. Please try again in a moment. ('
                + e.getMessage() + ')');
        }
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while reading the document: ' + res.getBody());
        }
        Blob pdf = res.getBodyAsBlob();
        if (pdf.size() > MAX_COMBINED_FILE_BYTES) {
            throw newAuraException('This document is too large to open here ('
                + (pdf.size() / 1048576.0).setScale(1) + ' MB).');
        }
        return EncodingUtil.base64Encode(pdf);
    }

    /**
     * @description  Generate Documents: audit of a download. One Customer_Pages_Audit_Trail__c record per downloaded
     *               file (Download of one document, or each document in a Download All PDF), with the Customer CIF,
     *               Case Number, Case Type, current user, file name, Page Name = Specific Case Detail and User Action = Downloaded
     *               (Date/Time is a formula field on the object, so it is not set here).
     *               Called by the LWC BEFORE the file is saved, so no download happens without its audit record.
     * @param        recordId   the Case
     * @param        fileNames  the names of the downloaded documents
     * @return       the number of audit records created
     */
    @AuraEnabled
    public static Integer logDocumentsDownloaded(Id recordId, List<String> fileNames) {
        List<String> names = new List<String>();
        if (fileNames != null) {
            for (String fileName : fileNames) {
                if (String.isNotBlank(fileName)) {
                    names.add(fileName.trim());
                }
            }
        }
        if (recordId == null || names.isEmpty() || names.size() > MAX_AUDIT_FILES) {
            throw newAuraException('The download could not be recorded: no valid documents were given.');
        }
        List<Case> cases = [SELECT Id, CaseNumber, Type, Account.CIF__pc FROM Case WHERE Id = :recordId LIMIT 1];
        if (cases.isEmpty()) {
            throw newAuraException('The download could not be recorded: the Case was not found.');
        }
        Case cse = cases[0];
        List<Customer_Pages_Audit_Trail__c> audits = new List<Customer_Pages_Audit_Trail__c>();
        for (String fileName : names) {
            audits.add(new Customer_Pages_Audit_Trail__c(
                Customer_CIF__c = cse.Account?.CIF__pc,
                Case_Number__c = cse.CaseNumber,
                Case_Type__c = String.isNotBlank(cse.Type) ? cse.Type : LOAN_CASE_TYPE,
                User__c = UserInfo.getUserId(),
                File_Name__c = fileName.left(200),
                Page_Name__c = AUDIT_PAGE_NAME,
                User_Action__c = 'Downloaded'
            ));
        }
        try {
            insert audits;
        } catch (DmlException e) {
            throw newAuraException('The download could not be recorded in the audit trail: ' + e.getDmlMessage(0));
        }
        return audits.size();
    }

    /**
     * @description  For View Documents: the customer-signed documents of the Case.
     *               Looks at the Case's latest SENT / DELIVERED / COMPLETED envelope:
     *               - none            -> hasEnvelope false (nothing was sent to the customer yet);
     *               - not Completed   -> signed false (the customer has not finished signing);
     *               - Completed       -> signed true, with the LATEST signed copy of each document on the Case
     *                                    (see latestCopies), in the order of the envelope's documents in DocuSign
     *                                    (see orderLikeEnvelope).
     * @return       hasEnvelope, envelopeId, status, signed, caseNumber,
     *               documents [{ contentDocumentId, name, receivedOn }].
     **/
    @AuraEnabled
    public static Map<String, Object> getSignedDocuments(Id recordId) {
        List<Case> cases = [SELECT CaseNumber FROM Case WHERE Id = :recordId LIMIT 1];
        Map<String, Object> result = new Map<String, Object>{
            'hasEnvelope' => false, 'envelopeId' => null, 'status' => null, 'signed' => false,
            'caseNumber' => cases.isEmpty() ? null : cases[0].CaseNumber,
            'documents' => new List<Map<String, Object>>()
        };
        List<dfsle__EnvelopeStatus__c> latest = [
            SELECT dfsle__DocuSignId__c, dfsle__Status__c
            FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__Status__c IN :SENT_STATUSES
              AND dfsle__DocuSignId__c != null
            ORDER BY CreatedDate DESC
            LIMIT 1
        ];
        if (latest.isEmpty()) {
            return result;
        }
        result.put('hasEnvelope', true);
        result.put('envelopeId', latest[0].dfsle__DocuSignId__c);
        result.put('status', latest[0].dfsle__Status__c);
        if (latest[0].dfsle__Status__c != SIGNED_STATUS) {
            return result;
        }
        result.put('signed', true);
        result.put('documents', signedFiles(recordId, latest[0].dfsle__DocuSignId__c));
        return result;
    }

    /**
     * @description  For "Preview All" / "Download All": the content (base64) of ONE signed file of the Case, which
     *               the LWC joins with the other ticked files into one PDF. One file per call keeps each call within
     *               the 6 MB Apex heap (the file and its base64 text are both in memory: about 2.3 times its size).
     * @return       The file content as base64.
     **/
    @AuraEnabled
    public static String getSignedFileContent(Id recordId, Id contentDocumentId) {
        Integer onCase = [
            SELECT COUNT() FROM ContentDocumentLink
            WHERE LinkedEntityId = :recordId AND ContentDocumentId = :contentDocumentId
        ];
        if (onCase == 0) {
            throw newAuraException('This file is not on this Case.');
        }
        List<ContentVersion> versions = [
            SELECT Id, Title, ContentSize FROM ContentVersion
            WHERE ContentDocumentId = :contentDocumentId AND IsLatest = true
            LIMIT 1
        ];
        if (versions.isEmpty()) {
            throw newAuraException('The file could not be found.');
        }
        if (versions[0].ContentSize > MAX_COMBINED_FILE_BYTES) {
            throw newAuraException('"' + versions[0].Title + '" is too large to add to the combined PDF ('
                + (versions[0].ContentSize / 1048576.0).setScale(1) + ' MB). Preview or Download it on its own.');
        }
        return EncodingUtil.base64Encode([SELECT VersionData FROM ContentVersion WHERE Id = :versions[0].Id].VersionData);
    }

    // Latest signed copy of each PDF file on the Case that is a document of the envelope or whose title contains
    // one of the DocuSign file keywords, in envelope order.
    private static List<Map<String, Object>> signedFiles(Id recordId, String envelopeId) {
        List<String> keywords = new List<String>();
        for (String word : System.Label.Loans_DocuSignFilesKeywords.split(';')) {
            if (String.isNotBlank(word)) {
                keywords.add(matchText(word.trim()));
            }
        }
        List<SignedFile> files = new List<SignedFile>();
        for (ContentDocumentLink link : [
            SELECT ContentDocumentId, ContentDocument.Title, ContentDocument.FileExtension, ContentDocument.CreatedDate
            FROM ContentDocumentLink
            WHERE LinkedEntityId = :recordId
        ]) {
            String title = link.ContentDocument.Title;
            if (title == null || link.ContentDocument.FileExtension == null
                || link.ContentDocument.FileExtension.toLowerCase() != 'pdf') {
                continue;
            }
            SignedFile f = new SignedFile(link.ContentDocumentId, stripPdfExtension(title), link.ContentDocument.CreatedDate);
            f.keywordMatch = isSignedDocumentTitle(title, keywords);
            files.add(f);
        }
        if (!files.isEmpty()) {
            Map<String, Integer> copiesPerSigning = orderLikeEnvelope(files, envelopeId);
            // A signed document: its name is a document of the envelope, or it matches the DocuSign file keywords
            List<SignedFile> signed = new List<SignedFile>();
            for (SignedFile f : files) {
                if (f.keywordMatch || f.position < NOT_IN_ENVELOPE_POSITION) {
                    signed.add(f);
                }
            }
            files = signed.isEmpty() ? signed : latestCopies(signed, copiesPerSigning, envelopeId);
        }
        files.sort();
        List<Map<String, Object>> documents = new List<Map<String, Object>>();
        for (SignedFile f : files) {
            documents.add(new Map<String, Object>{
                'contentDocumentId' => f.contentDocumentId, 'name' => f.name, 'receivedOn' => f.receivedOn
            });
        }
        return documents;
    }

    /**
     * @description  True when the file title is one of the DocuSign documents: it contains a keyword of
     *               Label.Loans_DocuSignFilesKeywords, or it is a Manager's Cheque page. Spaces and underscores
     *               are ignored and a curly apostrophe counts as a straight one, so
     *               "BH2310061-ila_Manager's_Cheque_-_V5-ila" matches the keyword "ila Manager's Cheque" and
     *               "Loan_DetailedRepaymentScheduleForm_53" matches "Repayment Schedule Form".
     **/
    @TestVisible
    private static Boolean isSignedDocumentTitle(String title, List<String> keywords) {
        String text = matchText(title);
        if (text.contains('manager\'scheque') || text.contains('managerscheque')) {
            return true;
        }
        for (String word : keywords) {
            String keyword = matchText(word);
            if (String.isNotBlank(keyword) && text.contains(keyword)) {
                return true;
            }
        }
        return false;
    }

    private static String matchText(String value) {
        return value == null ? '' : value.toLowerCase().replace('\u2019', '\'').replaceAll('[\\s_]', '');
    }

    /**
     * @description  Gives each file the position of its document in the envelope, as DocuSign lists them
     *               (GET /envelopes/{id}/documents, one read-only call). The file title is the document name
     *               without ".pdf". Files of documents that are not in this envelope (e.g. copies from an earlier
     *               signing) come after the envelope's documents, and the Certificate of Completion comes last,
     *               as in DocuSign. If DocuSign cannot be reached, every file keeps the same position, so the list
     *               falls back to newest first: the signed documents are still shown.
     * @return       How many documents of each name the envelope holds (e.g. 28 for the Manager's Cheque pages,
     *               which all have the same name), or null when DocuSign could not be read.
     **/
    @TestVisible
    private static Map<String, Integer> orderLikeEnvelope(List<SignedFile> files, String envelopeId) {
        Map<String, Integer> positions = new Map<String, Integer>();
        Map<String, Integer> counts;
        try {
            HttpResponse res = callDocuSign(envelopeId, '/documents');
            if (res.getStatusCode() == 200) {
                counts = new Map<String, Integer>();
                List<Object> docs = (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody()))
                    .get('envelopeDocuments');
                for (Object o : (docs == null ? new List<Object>() : docs)) {
                    Map<String, Object> d = (Map<String, Object>) o;
                    String key = orderKey((String) d.get('name'));
                    if ((String) d.get('type') != 'content') {
                        continue;
                    }
                    if (!positions.containsKey(key)) {
                        positions.put(key, positions.size());
                    }
                    counts.put(key, (counts.containsKey(key) ? counts.get(key) : 0) + 1);
                }
            }
        } catch (Exception e) {
            counts = null;
            System.debug(LoggingLevel.WARN, 'Signed documents shown newest first; envelope order not read: ' + e.getMessage());
        }
        for (SignedFile f : files) {
            String key = orderKey(f.name);
            if (key.replace(' ', '').contains(CERTIFICATE_FILE_KEYWORD)) {
                f.position = CERTIFICATE_POSITION;
            } else if (positions.containsKey(key)) {
                f.position = positions.get(key);
            } else {
                f.position = NOT_IN_ENVELOPE_POSITION;
            }
        }
        return counts;
    }

    /**
     * @description  When the customer has signed the same document more than once, keeps only the copy (or copies)
     *               of the LATEST signing:
     *               - Certificate of Completion: one, the certificate of the current envelope (its title holds the
     *                 envelope id), otherwise the newest one.
     *               - A document of the current envelope: the newest N files of that name, where N is how many
     *                 documents of that name the envelope holds (1 normally, 28 for 28 Manager's Cheque pages).
     *               - Any document: only files received within SAME_SIGNING_MINUTES of its newest copy, so an
     *                 older signing is never mixed in (this alone is used when DocuSign could not be read).
     **/
    @TestVisible
    private static List<SignedFile> latestCopies(List<SignedFile> files, Map<String, Integer> copiesPerSigning,
                                                 String envelopeId) {
        Map<String, List<SignedFile>> byDocument = new Map<String, List<SignedFile>>();
        for (SignedFile f : files) {
            String key = f.position == CERTIFICATE_POSITION ? CERTIFICATE_FILE_KEYWORD : orderKey(f.name);
            if (!byDocument.containsKey(key)) {
                byDocument.put(key, new List<SignedFile>());
            }
            byDocument.get(key).add(f);
        }
        List<SignedFile> latest = new List<SignedFile>();
        for (String key : byDocument.keySet()) {
            List<SignedFile> copies = byDocument.get(key);
            copies.sort(); // same position: newest first
            if (key == CERTIFICATE_FILE_KEYWORD) {
                SignedFile pick = copies[0];
                for (SignedFile c : copies) {
                    if (String.isNotBlank(envelopeId) && c.name.toLowerCase().contains(envelopeId.toLowerCase())) {
                        pick = c;
                        break;
                    }
                }
                latest.add(pick);
                continue;
            }
            Integer keep = (copiesPerSigning != null && copiesPerSigning.containsKey(key))
                ? copiesPerSigning.get(key) : copies.size();
            Datetime signingStart = copies[0].receivedOn.addMinutes(-SAME_SIGNING_MINUTES);
            for (Integer i = 0; i < copies.size() && i < keep; i++) {
                if (copies[i].receivedOn >= signingStart) {
                    latest.add(copies[i]);
                }
            }
        }
        return latest;
    }

    private static String orderKey(String name) {
        String key = name == null ? '' : name.trim().toLowerCase();
        return key.endsWith('.pdf') ? key.left(key.length() - 4).trim() : key;
    }

    // Envelope order first; the same document received more than once: newest first, then title order.
    @TestVisible
    private class SignedFile implements Comparable {
        @TestVisible Id contentDocumentId;
        @TestVisible String name;
        @TestVisible Datetime receivedOn;
        @TestVisible Integer position = NOT_IN_ENVELOPE_POSITION;
        @TestVisible Boolean keywordMatch = false;
        @TestVisible SignedFile(Id contentDocumentId, String name, Datetime receivedOn) {
            this.contentDocumentId = contentDocumentId;
            this.name = name;
            this.receivedOn = receivedOn;
        }
        public Integer compareTo(Object other) {
            SignedFile o = (SignedFile) other;
            if (position != o.position) {
                return position < o.position ? -1 : 1;
            }
            if (receivedOn != o.receivedOn) {
                return receivedOn > o.receivedOn ? -1 : 1;
            }
            return name.compareTo(o.name);
        }
    }

    /**
     * @description  Documents of the Case's latest sent envelope.
     * @return       envelopeId, status and documents (documentId, name), including the Certificate of Completion.
     **/
    @AuraEnabled
    public static Map<String, Object> getEnvelopeDocuments(Id recordId) {
        dfsle__EnvelopeStatus__c envelope = findLatestSentEnvelope(recordId);
        if (envelope == null) {
            throw newAuraException('There is no sent DocuSign envelope with the full loan documents on this Case. Click "Generate Documents" first.');
        }
        String envelopeId = envelope.dfsle__DocuSignId__c;

        HttpResponse res = callDocuSign(envelopeId, '/documents');
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while listing the documents: ' + res.getBody());
        }

        List<Map<String, Object>> documents = new List<Map<String, Object>>();
        Map<String, Object> body = (Map<String, Object>) JSON.deserializeUntyped(res.getBody());
        List<Object> envelopeDocuments = (List<Object>) body.get('envelopeDocuments');
        if (envelopeDocuments != null) {
            for (Object o : envelopeDocuments) {
                Map<String, Object> d = (Map<String, Object>) o;
                String type = (String) d.get('type');
                if (type == 'summary') {
                    // Certificate of Completion (DocuSign names it "Summary")
                    documents.add(new Map<String, Object>{
                        'documentId' => CERTIFICATE_DOCUMENT_ID,
                        'name'       => CERTIFICATE_NAME
                    });
                } else if (type == 'content') {
                    documents.add(new Map<String, Object>{
                        'documentId' => (String) d.get('documentId'),
                        'name'       => stripPdfExtension((String) d.get('name'))
                    });
                }
            }
        }
        return new Map<String, Object>{
            'envelopeId' => envelopeId,
            'status'     => envelope.dfsle__Status__c,
            'documents'  => documents
        };
    }

    /**
     * @description  Downloads ONE document of the envelope from DocuSign and saves it as a temporary PDF file
     *               (private to the running user), which is deleted after FILE_CLEANUP_DELAY_MINUTES.
     * @return       contentDocumentId and title of the saved file.
     **/
    @AuraEnabled
    public static Map<String, String> getDocumentFile(Id recordId, String envelopeId, String documentId, String documentName) {
        // Only documents of an envelope that belongs to this Case, and only real document ids or the
        // Certificate of Completion (not "combined", "archive", "portfolio", ...).
        if (String.isBlank(documentId)
            || !(Pattern.matches('[0-9]{1,6}', documentId) || documentId == CERTIFICATE_DOCUMENT_ID)) {
            throw newAuraException('Invalid document.');
        }
        Integer owned = [
            SELECT COUNT() FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__DocuSignId__c = :envelopeId
              AND dfsle__Status__c IN :SENT_STATUSES
        ];
        if (owned == 0) {
            throw newAuraException('This DocuSign envelope does not belong to this Case or has not been sent.');
        }

        HttpResponse res = callDocuSign(envelopeId, '/documents/' + documentId);
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while downloading the document: ' + res.getBody());
        }

        String name = String.isBlank(documentName) ? 'Document ' + documentId : stripPdfExtension(documentName);
        String title = (FILE_TITLE_PREFIX + name).abbreviate(255);
        // No FirstPublishLocationId: private library of the running user (see class header).
        ContentVersion cv = new ContentVersion(
            Title        = title,
            PathOnClient = title + '.pdf',
            VersionData  = res.getBodyAsBlob(),
            Description  = 'DocuSign document ' + documentId + ' of envelope ' + envelopeId + ' (Case ' + recordId
                         + '). Deleted automatically after ' + FILE_CLEANUP_DELAY_MINUTES + ' minutes.'
        );
        insert cv;
        Id contentDocumentId = [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;

        // Delete THIS file only, after the delay (null Case = file must be in users' libraries only).
        System.enqueueJob(new DocuSignPackCleanupJob(contentDocumentId, null), FILE_CLEANUP_DELAY_MINUTES);

        return new Map<String, String>{ 'contentDocumentId' => contentDocumentId, 'title' => title };
    }

    /**
     * @description  Latest sent envelope of the Case that holds the FULL loan pack. Envelopes sent by
     *               "Send to Customer by Email" with only the ticked documents carry the custom field
     *               DocuSignSelectedDocumentsSender.PARTIAL_FIELD_NAME and are skipped.
     **/
    private static dfsle__EnvelopeStatus__c findLatestSentEnvelope(Id recordId) {
        List<dfsle__EnvelopeStatus__c> envelopes = [
            SELECT dfsle__DocuSignId__c, dfsle__Status__c
            FROM dfsle__EnvelopeStatus__c
            WHERE dfsle__SourceId__c = :recordId
              AND dfsle__Status__c IN :SENT_STATUSES
              AND dfsle__DocuSignId__c != null
            ORDER BY CreatedDate DESC
            LIMIT 10
        ];
        for (dfsle__EnvelopeStatus__c envelope : envelopes) {
            if (!isPartialPack(envelope.dfsle__DocuSignId__c)) {
                return envelope;
            }
        }
        return null;
    }

    private static Boolean isPartialPack(String envelopeId) {
        HttpResponse res = callDocuSign(envelopeId, '/custom_fields');
        if (res.getStatusCode() != 200) {
            throw newAuraException('DocuSign returned ' + res.getStatusCode() + ' while reading the envelope: ' + res.getBody());
        }
        List<Object> fields = (List<Object>) ((Map<String, Object>) JSON.deserializeUntyped(res.getBody())).get('textCustomFields');
        for (Object o : (fields == null ? new List<Object>() : fields)) {
            Map<String, Object> f = (Map<String, Object>) o;
            if (f.get('name') == DocuSignSelectedDocumentsSender.PARTIAL_FIELD_NAME
                && f.get('value') == DocuSignSelectedDocumentsSender.PARTIAL_FIELD_VALUE) {
                return true;
            }
        }
        return false;
    }

    private static HttpResponse callDocuSign(String envelopeId, String path) {
        HttpRequest req = new HttpRequest();
        req.setEndpoint('callout:Docusign_eSign/restapi/v2.1/accounts/' + System.Label.DocuSign_AccountId
                        + '/envelopes/' + envelopeId + path);
        req.setMethod('GET');
        req.setTimeout(120000);
        return new Http().send(req);
    }

    private static String stripPdfExtension(String name) {
        if (name == null) {
            return null;
        }
        return name.toLowerCase().endsWith('.pdf') ? name.left(name.length() - 4) : name;
    }

    private static AuraHandledException newAuraException(String message) {
        AuraHandledException e = new AuraHandledException(message);
        e.setMessage(message);
        return e;
    }
}
