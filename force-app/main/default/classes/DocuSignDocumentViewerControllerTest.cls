@isTest
private class DocuSignDocumentViewerControllerTest {

    private static final String ENVELOPE_ID = '4406245e-ff9f-8709-8102-631ebecf0aa2';
    private static final String PARTIAL_ENVELOPE_ID = 'dd772215-f5c0-81ba-8094-d683f0c60c21';
    // Envelope that also holds a document whose name is not in Label.Loans_DocuSignFilesKeywords
    private static final String WELCOME_ENVELOPE_ID = '5b0c1d2e-3f40-4a5b-8c6d-7e8f90a1b2c3';

    @testSetup
    static void makeData() {
        Id rtId = Schema.SObjectType.Case.getRecordTypeInfosByDeveloperName().get('LoanFinanceServiceRequest').getRecordTypeId();
        Account acc = (Account) TestDataFactory.createSObject(
            new Account(CIF__pc = '123456', CustomerStatus__c = null, Subscription_Model__pc = 'ila',
                        Archived__pc = false, Region_Flag__pc = 'Bahrain'),
            'TestFactoryDefaults.AccountDefaults', true);
        acc = [SELECT Id, PersonContactId FROM Account WHERE Id = :acc.Id];
        Case c = (Case) TestDataFactory.createSObject(
            new Case(RecordTypeId = rtId, ContactId = acc.PersonContactId, AccountId = acc.Id, Case_Model__c = 'ila'),
            'TestFactoryDefaults.CaseDefaults', true);
        insert new dfsle__EnvelopeStatus__c(
            dfsle__SourceId__c = c.Id,
            dfsle__Status__c = 'Delivered',
            dfsle__DocuSignId__c = ENVELOPE_ID
        );
    }

    private class DocuSignMock implements HttpCalloutMock {
        private Integer statusCode;
        DocuSignMock(Integer statusCode) { this.statusCode = statusCode; }
        public HttpResponse respond(HttpRequest req) {
            HttpResponse res = new HttpResponse();
            res.setStatusCode(statusCode);
            if (statusCode != 200) {
                res.setBody('{"errorCode":"ENVELOPE_DOES_NOT_EXIST"}');
            } else if (req.getEndpoint().endsWith('/custom_fields')) {
                res.setBody(req.getEndpoint().contains(PARTIAL_ENVELOPE_ID)
                    ? '{"textCustomFields":[{"name":"' + DocuSignSelectedDocumentsSender.PARTIAL_FIELD_NAME
                      + '","value":"' + DocuSignSelectedDocumentsSender.PARTIAL_FIELD_VALUE + '"}]}'
                    : '{"textCustomFields":[]}');
            } else if (req.getEndpoint().endsWith('/documents')) {
                res.setBody('{"envelopeId":"' + ENVELOPE_ID + '","envelopeDocuments":['
                    + '{"documentId":"1","name":"Loan Application Form_ila.pdf","type":"content"},'
                    + '{"documentId":"2","name":"Promissory Note.pdf","type":"content"},'
                    + (req.getEndpoint().contains(WELCOME_ENVELOPE_ID)
                       ? '{"documentId":"3","name":"Welcome Letter.pdf","type":"content"},' : '')
                    + '{"documentId":"certificate","name":"Summary","type":"summary"}]}');
            } else {
                res.setHeader('Content-Type', 'application/pdf');
                res.setBodyAsBlob(Blob.valueOf('%PDF-1.4 test document'));
            }
            return res;
        }
    }

    private static Case getCase() {
        return [SELECT Id FROM Case LIMIT 1];
    }

    @isTest
    static void listsDocumentsWithCertificate() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));
        Test.startTest();
        Map<String, Object> result = DocuSignDocumentViewerController.getEnvelopeDocuments(getCase().Id);
        Test.stopTest();

        System.assertEquals(ENVELOPE_ID, result.get('envelopeId'));
        System.assertEquals('Delivered', result.get('status'));
        List<Map<String, Object>> docs = (List<Map<String, Object>>) result.get('documents');
        System.assertEquals(3, docs.size(), 'The two documents and the Certificate of Completion');
        System.assertEquals('Loan Application Form_ila', docs[0].get('name'), '.pdf is removed from the name');
        System.assertEquals(DocuSignDocumentViewerController.CERTIFICATE_DOCUMENT_ID, docs[2].get('documentId'));
        System.assertEquals(DocuSignDocumentViewerController.CERTIFICATE_NAME, docs[2].get('name'));
    }

    @isTest
    static void skipsNewerPartialEnvelope() {
        Id caseId = getCase().Id;
        dfsle__EnvelopeStatus__c partial = new dfsle__EnvelopeStatus__c(
            dfsle__SourceId__c = caseId, dfsle__Status__c = 'Completed', dfsle__DocuSignId__c = PARTIAL_ENVELOPE_ID);
        insert partial;
        Test.setCreatedDate(partial.Id, Datetime.now().addMinutes(5));
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));

        Test.startTest();
        Map<String, Object> result = DocuSignDocumentViewerController.getEnvelopeDocuments(caseId);
        Test.stopTest();

        System.assertEquals(ENVELOPE_ID, result.get('envelopeId'), 'The newer partial envelope must be skipped');
    }

    @isTest
    static void onlyPartialEnvelopesIsRejected() {
        update new dfsle__EnvelopeStatus__c(Id = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1].Id,
                                            dfsle__DocuSignId__c = PARTIAL_ENVELOPE_ID);
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));
        Boolean thrown = false;
        Test.startTest();
        try {
            DocuSignDocumentViewerController.getEnvelopeDocuments(getCase().Id);
        } catch (AuraHandledException e) {
            thrown = true;
        }
        Test.stopTest();
        System.assert(thrown, 'A Case with only partial envelopes has no full pack to show');
    }

    @isTest
    static void noSentEnvelopeIsRejected() {
        delete [SELECT Id FROM dfsle__EnvelopeStatus__c];
        Boolean thrown = false;
        try {
            DocuSignDocumentViewerController.getEnvelopeDocuments(getCase().Id);
        } catch (AuraHandledException e) {
            thrown = true;
        }
        System.assert(thrown, 'A Case without a sent envelope should be rejected');
    }

    @isTest
    static void listErrorFromDocuSignIsReported() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(404));
        Boolean thrown = false;
        Test.startTest();
        try {
            DocuSignDocumentViewerController.getEnvelopeDocuments(getCase().Id);
        } catch (AuraHandledException e) {
            thrown = e.getMessage().contains('404');
        }
        Test.stopTest();
        System.assert(thrown, 'The DocuSign error should be shown');
    }

    @isTest
    static void savesPrivateFileAndDeletesItLater() {
        Id caseId = getCase().Id;
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));

        Test.startTest();
        Map<String, String> file = DocuSignDocumentViewerController.getDocumentFile(caseId, ENVELOPE_ID, '1', 'Loan Application Form_ila');
        Id docId = file.get('contentDocumentId');
        System.assertEquals(DocuSignDocumentViewerController.FILE_TITLE_PREFIX + 'Loan Application Form_ila', file.get('title'));
        System.assertEquals(0, [SELECT COUNT() FROM ContentDocumentLink WHERE LinkedEntityId = :caseId],
            'The document must not be attached to the Case');
        System.assertEquals(0, [SELECT COUNT() FROM Content__c WHERE Case__c = :caseId],
            'No Content__c record may be created');
        Test.stopTest(); // runs the cleanup job

        System.assertEquals(0, [SELECT COUNT() FROM ContentDocument WHERE Id = :docId],
            'The temporary file should be deleted by the cleanup job');
    }

    @isTest
    static void fetchesCertificateOfCompletion() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));
        Test.startTest();
        Map<String, String> file = DocuSignDocumentViewerController.getDocumentFile(getCase().Id, ENVELOPE_ID,
            DocuSignDocumentViewerController.CERTIFICATE_DOCUMENT_ID, DocuSignDocumentViewerController.CERTIFICATE_NAME);
        System.assertEquals(DocuSignDocumentViewerController.FILE_TITLE_PREFIX + 'Certificate of Completion', file.get('title'));
        Test.stopTest();
    }

    @isTest
    static void rejectsInvalidDocumentId() {
        Boolean thrown = false;
        try {
            DocuSignDocumentViewerController.getDocumentFile(getCase().Id, ENVELOPE_ID, 'combined', 'All');
        } catch (AuraHandledException e) {
            thrown = true;
        }
        System.assert(thrown, 'Only numeric document ids are allowed');
    }

    @isTest
    static void rejectsEnvelopeOfAnotherCase() {
        Boolean thrown = false;
        try {
            DocuSignDocumentViewerController.getDocumentFile(getCase().Id, 'another-envelope', '1', 'Doc');
        } catch (AuraHandledException e) {
            thrown = true;
        }
        System.assert(thrown, 'An envelope that is not on this Case must be rejected');
    }

    @isTest
    static void documentErrorFromDocuSignIsReported() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(500));
        Boolean thrown = false;
        Test.startTest();
        try {
            DocuSignDocumentViewerController.getDocumentFile(getCase().Id, ENVELOPE_ID, '1', 'Doc');
        } catch (AuraHandledException e) {
            thrown = e.getMessage().contains('500');
        }
        Test.stopTest();
        System.assert(thrown, 'The DocuSign error should be shown');
    }

    // ---------- getSignedDocuments (View Documents) ----------

    private static Id addCaseFile(Id caseId, String title, String extension) {
        ContentVersion cv = new ContentVersion(Title = title, PathOnClient = title + '.' + extension,
                                               VersionData = Blob.valueOf('%PDF-1.4 signed'), FirstPublishLocationId = caseId);
        insert cv;
        return [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;
    }

    @isTest
    static void listsSignedFilesOfCompletedEnvelope() {
        Id caseId = getCase().Id;
        update new dfsle__EnvelopeStatus__c(Id = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1].Id,
                                            dfsle__Status__c = 'Completed');
        Id signedId = addCaseFile(caseId, 'Loan Application Form_ila', 'pdf');
        addCaseFile(caseId, 'Customer passport', 'pdf');            // not a DocuSign document
        addCaseFile(caseId, 'Loan Application Form photo', 'png'); // not a PDF
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));

        Test.startTest();
        Map<String, Object> result = DocuSignDocumentViewerController.getSignedDocuments(caseId);
        Test.stopTest();

        System.assertEquals(true, result.get('hasEnvelope'));
        System.assertEquals(true, result.get('signed'));
        System.assertEquals('Completed', result.get('status'));
        System.assertEquals(ENVELOPE_ID, result.get('envelopeId'));
        List<Map<String, Object>> docs = (List<Map<String, Object>>) result.get('documents');
        System.assertEquals(1, docs.size(), 'Only the signed PDF matching the DocuSign keywords');
        System.assertEquals(signedId, docs[0].get('contentDocumentId'));
        System.assertEquals('Loan Application Form_ila', docs[0].get('name'));
        System.assertNotEquals(null, docs[0].get('receivedOn'));
    }

    @isTest
    static void sortsNewestSigningFirst() {
        Datetime now = Datetime.now();
        List<DocuSignDocumentViewerController.SignedFile> files = new List<DocuSignDocumentViewerController.SignedFile>{
            new DocuSignDocumentViewerController.SignedFile(null, 'Tax Invoice', now.addDays(-2)),
            new DocuSignDocumentViewerController.SignedFile(null, 'Promissory Note', now),
            new DocuSignDocumentViewerController.SignedFile(null, 'Loan Application Form', now)
        };
        files.sort();
        System.assertEquals('Loan Application Form', files[0].name, 'Newest first, then by title');
        System.assertEquals('Promissory Note', files[1].name);
        System.assertEquals('Tax Invoice', files[2].name, 'The older signing comes last');
    }

    @isTest
    static void notSignedYetReturnsNoDocuments() {
        Id caseId = getCase().Id;
        addCaseFile(caseId, 'Loan Application Form_ila', 'pdf');
        Map<String, Object> result = DocuSignDocumentViewerController.getSignedDocuments(caseId);
        System.assertEquals(true, result.get('hasEnvelope'));
        System.assertEquals(false, result.get('signed'), 'The envelope is only Delivered');
        System.assertEquals('Delivered', result.get('status'));
        System.assertEquals(0, ((List<Object>) result.get('documents')).size());
    }

    @isTest
    static void noEnvelopeSentYet() {
        delete [SELECT Id FROM dfsle__EnvelopeStatus__c];
        Map<String, Object> result = DocuSignDocumentViewerController.getSignedDocuments(getCase().Id);
        System.assertEquals(false, result.get('hasEnvelope'));
        System.assertEquals(false, result.get('signed'));
    }

    private static List<String> signedNames(Id caseId) {
        List<String> names = new List<String>();
        for (Object o : (List<Object>) DocuSignDocumentViewerController.getSignedDocuments(caseId).get('documents')) {
            names.add((String) ((Map<String, Object>) o).get('name'));
        }
        return names;
    }

    @isTest
    static void ordersSignedFilesLikeTheEnvelope() {
        Id caseId = getCase().Id;
        update new dfsle__EnvelopeStatus__c(Id = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1].Id,
                                            dfsle__Status__c = 'Completed');
        addCaseFile(caseId, 'CertificateOfCompletion_' + ENVELOPE_ID, 'pdf');
        addCaseFile(caseId, 'Tax Invoice', 'pdf');                 // not in the envelope
        addCaseFile(caseId, 'Promissory Note', 'pdf');
        addCaseFile(caseId, 'Loan Application Form_ila', 'pdf');
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200)); // envelope: Loan Application Form_ila, Promissory Note

        Test.startTest();
        List<String> names = signedNames(caseId);
        Test.stopTest();

        System.assertEquals(new List<String>{ 'Loan Application Form_ila', 'Promissory Note', 'Tax Invoice',
                                              'CertificateOfCompletion_' + ENVELOPE_ID }, names,
            'Envelope documents in envelope order, then other files, then the certificate');
    }

    @isTest
    static void signedFilesStillShownWhenDocuSignFails() {
        Id caseId = getCase().Id;
        update new dfsle__EnvelopeStatus__c(Id = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1].Id,
                                            dfsle__Status__c = 'Completed');
        addCaseFile(caseId, 'CertificateOfCompletion_' + ENVELOPE_ID, 'pdf');
        addCaseFile(caseId, 'Promissory Note', 'pdf');
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(500));

        Test.startTest();
        List<String> names = signedNames(caseId);
        Test.stopTest();

        System.assertEquals(2, names.size(), 'A DocuSign error must not hide the signed documents');
        System.assertEquals('CertificateOfCompletion_' + ENVELOPE_ID, names[1], 'The certificate is still last');
    }

    // ---------- latest signed copy only ----------

    private static final String CHEQUE = 'ila_Manager\'s_Cheque_-_V5-ila';

    private static DocuSignDocumentViewerController.SignedFile file(String name, Datetime receivedOn, Integer position) {
        DocuSignDocumentViewerController.SignedFile f = new DocuSignDocumentViewerController.SignedFile(null, name, receivedOn);
        f.position = position;
        return f;
    }

    // Names of the kept files (" (old)" for a copy of an earlier signing), sorted so the check ignores order
    private static List<String> describe(List<DocuSignDocumentViewerController.SignedFile> files) {
        List<String> out = new List<String>();
        for (DocuSignDocumentViewerController.SignedFile f : files) {
            out.add(f.name + (f.receivedOn < Datetime.now().addDays(-1) ? ' (old)' : ''));
        }
        out.sort();
        return out;
    }

    private static List<String> sorted(List<String> names) {
        names.sort();
        return names;
    }

    @isTest
    static void keepsOnlyTheLatestSignedCopies() {
        Datetime now = Datetime.now();
        Datetime old = now.addDays(-3);
        List<DocuSignDocumentViewerController.SignedFile> files = new List<DocuSignDocumentViewerController.SignedFile>{
            file('Promissory Note', old, 0),
            file('Promissory Note', now, 0),
            file(CHEQUE, old, 1), file(CHEQUE, old, 1),
            file(CHEQUE, now, 1), file(CHEQUE, now.addSeconds(5), 1),
            file('CertificateOfCompletion_' + PARTIAL_ENVELOPE_ID, old, 100001),
            file('CertificateOfCompletion_' + ENVELOPE_ID, now, 100001)
        };
        Map<String, Integer> copiesPerSigning = new Map<String, Integer>{ 'promissory note' => 1, CHEQUE.toLowerCase() => 2 };

        List<String> kept = describe(DocuSignDocumentViewerController.latestCopies(files, copiesPerSigning, ENVELOPE_ID));

        System.assertEquals(sorted(new List<String>{ 'Promissory Note', CHEQUE, CHEQUE, 'CertificateOfCompletion_' + ENVELOPE_ID }), kept,
            'Only the latest signing: one Promissory Note, both cheque pages, the current certificate');
    }

    @isTest
    static void keepsTheLatestSigningWhenDocuSignCannotBeRead() {
        Datetime now = Datetime.now();
        Datetime old = now.addDays(-3);
        List<DocuSignDocumentViewerController.SignedFile> files = new List<DocuSignDocumentViewerController.SignedFile>{
            file('Promissory Note', old, 100000),
            file('Promissory Note', now, 100000),
            file(CHEQUE, old, 100000),
            file(CHEQUE, now, 100000), file(CHEQUE, now.addSeconds(5), 100000),
            file('CertificateOfCompletion_' + ENVELOPE_ID, now, 100001),
            file('CertificateOfCompletion_' + PARTIAL_ENVELOPE_ID, now.addMinutes(1), 100001)
        };

        List<String> kept = describe(DocuSignDocumentViewerController.latestCopies(files, null, ENVELOPE_ID));

        System.assertEquals(sorted(new List<String>{ CHEQUE, CHEQUE, 'Promissory Note', 'CertificateOfCompletion_' + ENVELOPE_ID }), kept,
            'Files of the latest signing only, and the certificate of the current envelope');
    }

    @isTest
    static void listsManagerChequePages() {
        Id caseId = getCase().Id;
        update new dfsle__EnvelopeStatus__c(Id = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1].Id,
                                            dfsle__Status__c = 'Completed');
        addCaseFile(caseId, 'Loan Application Form_ila', 'pdf');
        addCaseFile(caseId, 'BH2310061-ila_Manager\'s_Cheque_-_V5-ila', 'pdf');
        addCaseFile(caseId, 'BH2310061-ila_Manager\'s_Cheque_-_V5-ila', 'pdf');
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));

        Test.startTest();
        List<String> names = signedNames(caseId);
        Test.stopTest();

        System.assertEquals(3, names.size(), 'Both cheque pages are signed documents too');
    }

    @isTest
    static void recognisesSignedDocumentTitles() {
        List<String> keywords = new List<String>{ 'ila manager\'s cheque', 'tax invoice' };
        System.assert(DocuSignDocumentViewerController.isSignedDocumentTitle('BH2310061-ila_Manager\'s_Cheque_-_V5-ila', keywords));
        System.assert(DocuSignDocumentViewerController.isSignedDocumentTitle('ila_buraq_Manager\u2019s_Cheque', new List<String>()));
        System.assert(DocuSignDocumentViewerController.isSignedDocumentTitle('Tax_Invoice - ila', keywords));
        System.assert(DocuSignDocumentViewerController.isSignedDocumentTitle('Loan_DetailedRepaymentScheduleForm_53',
            new List<String>{ 'Repayment Schedule Form' }));
        System.assert(DocuSignDocumentViewerController.isSignedDocumentTitle('16(b) - Personal Loan Agreement',
            new List<String>{ 'Personal Loan Agreement' }));
        System.assert(!DocuSignDocumentViewerController.isSignedDocumentTitle('Customer passport', keywords));
    }

    @isTest
    static void listsEnvelopeDocumentEvenWithoutKeyword() {
        Id caseId = getCase().Id;
        update new dfsle__EnvelopeStatus__c(Id = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1].Id,
                                            dfsle__Status__c = 'Completed', dfsle__DocuSignId__c = WELCOME_ENVELOPE_ID);
        addCaseFile(caseId, 'Welcome Letter', 'pdf');        // in the envelope, not in the keywords: listed
        addCaseFile(caseId, 'Customer passport', 'pdf');     // neither: not listed
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));

        Test.startTest();
        List<String> names = signedNames(caseId);
        Test.stopTest();

        System.assertEquals(new List<String>{ 'Welcome Letter' }, names);
    }

    // ---------- getSignedFileContent (Preview All / Download All) ----------

    @isTest
    static void returnsSignedFileContent() {
        Id caseId = getCase().Id;
        Id docId = addCaseFile(caseId, 'Promissory Note', 'pdf');
        String content = DocuSignDocumentViewerController.getSignedFileContent(caseId, docId);
        System.assertEquals('%PDF-1.4 signed', EncodingUtil.base64Decode(content).toString());
    }

    @isTest
    static void rejectsFileOfAnotherRecord() {
        Account other = [SELECT Id FROM Account LIMIT 1];
        Id docId = addCaseFile(other.Id, 'Promissory Note', 'pdf');
        Boolean thrown = false;
        try {
            DocuSignDocumentViewerController.getSignedFileContent(getCase().Id, docId);
        } catch (AuraHandledException e) {
            thrown = true;
        }
        System.assert(thrown, 'Only files on this Case can be read');
    }

    @isTest
    static void rejectsFileTooLargeToCombine() {
        Id caseId = getCase().Id;
        ContentVersion cv = new ContentVersion(Title = 'Big Agreement', PathOnClient = 'Big Agreement.pdf',
            VersionData = Blob.valueOf('%PDF-1.4 '.repeat(DocuSignDocumentViewerController.MAX_COMBINED_FILE_BYTES / 9 + 10)),
            FirstPublishLocationId = caseId);
        insert cv;
        Id docId = [SELECT ContentDocumentId FROM ContentVersion WHERE Id = :cv.Id].ContentDocumentId;
        String message;
        try {
            DocuSignDocumentViewerController.getSignedFileContent(caseId, docId);
        } catch (AuraHandledException e) {
            message = e.getMessage();
        }
        System.assert(message != null && message.contains('too large'), 'A file above the limit is refused: ' + message);
    }

    @isTest
    static void returnsCaseNumber() {
        Case c = [SELECT Id, CaseNumber FROM Case LIMIT 1];
        System.assertEquals(c.CaseNumber, DocuSignDocumentViewerController.getSignedDocuments(c.Id).get('caseNumber'));
    }

    // ---------- getDocumentsForSigning / getEnvelopeDocumentContent (Generate Documents) ----------

    @isTest
    static void listsDocumentsForSigningOfDeliveredEnvelope() {
        Case c = [SELECT Id, CaseNumber FROM Case LIMIT 1];
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));
        Test.startTest();
        Map<String, Object> result = DocuSignDocumentViewerController.getDocumentsForSigning(c.Id);
        Test.stopTest();

        System.assertEquals(true, result.get('hasEnvelope'));
        System.assertEquals(true, result.get('forSigning'), 'A Delivered envelope is waiting for signing');
        System.assertEquals(ENVELOPE_ID, result.get('envelopeId'));
        System.assertEquals('Delivered', result.get('status'));
        System.assertNotEquals(null, result.get('sentOn'));
        System.assertEquals(c.CaseNumber, result.get('caseNumber'));
        List<Map<String, Object>> docs = (List<Map<String, Object>>) result.get('documents');
        System.assertEquals(2, docs.size(), 'The two documents, without the Certificate of Completion');
        System.assertEquals('1', docs[0].get('documentId'));
        System.assertEquals('Loan Application Form_ila', docs[0].get('name'), '.pdf is removed from the name');
        System.assertEquals('Promissory Note', docs[1].get('name'), 'In the order of the envelope');
    }

    @isTest
    static void listsDocumentsForSigningOfSentEnvelope() {
        dfsle__EnvelopeStatus__c envelope = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1];
        envelope.dfsle__Status__c = 'Sent';
        update envelope;
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));
        Test.startTest();
        Map<String, Object> result = DocuSignDocumentViewerController.getDocumentsForSigning(getCase().Id);
        Test.stopTest();
        System.assertEquals(true, result.get('forSigning'));
        System.assertEquals(2, ((List<Object>) result.get('documents')).size());
    }

    @isTest
    static void completedEnvelopeListsNoDocumentsForSigning() {
        dfsle__EnvelopeStatus__c envelope = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1];
        envelope.dfsle__Status__c = 'Completed';
        update envelope;
        // No mock: a Completed envelope must not call DocuSign
        Map<String, Object> result = DocuSignDocumentViewerController.getDocumentsForSigning(getCase().Id);
        System.assertEquals(true, result.get('hasEnvelope'));
        System.assertEquals(false, result.get('forSigning'), 'The customer has already signed');
        System.assertEquals('Completed', result.get('status'));
        System.assertEquals(0, ((List<Object>) result.get('documents')).size());
    }

    @isTest
    static void noEnvelopeForSigning() {
        delete [SELECT Id FROM dfsle__EnvelopeStatus__c];
        Map<String, Object> result = DocuSignDocumentViewerController.getDocumentsForSigning(getCase().Id);
        System.assertEquals(false, result.get('hasEnvelope'));
        System.assertEquals(false, result.get('forSigning'));
    }

    @isTest
    static void listingErrorForSigningIsReported() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(404));
        String message;
        Test.startTest();
        try {
            DocuSignDocumentViewerController.getDocumentsForSigning(getCase().Id);
        } catch (AuraHandledException e) {
            message = e.getMessage();
        }
        Test.stopTest();
        System.assert(message != null && message.contains('404'), 'The DocuSign error should be shown: ' + message);
    }

    @isTest
    static void returnsEnvelopeDocumentContent() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(200));
        Test.startTest();
        String content = DocuSignDocumentViewerController.getEnvelopeDocumentContent(getCase().Id, ENVELOPE_ID, '1');
        Test.stopTest();
        System.assertEquals('%PDF-1.4 test document', EncodingUtil.base64Decode(content).toString());
    }

    @isTest
    static void envelopeDocumentErrorIsReported() {
        Test.setMock(HttpCalloutMock.class, new DocuSignMock(500));
        String message;
        Test.startTest();
        try {
            DocuSignDocumentViewerController.getEnvelopeDocumentContent(getCase().Id, ENVELOPE_ID, '1');
        } catch (AuraHandledException e) {
            message = e.getMessage();
        }
        Test.stopTest();
        System.assert(message != null && message.contains('500'), 'The DocuSign error should be shown: ' + message);
    }

    @isTest
    static void rejectsNonNumericDocumentForSigning() {
        Boolean thrown = false;
        try {
            DocuSignDocumentViewerController.getEnvelopeDocumentContent(getCase().Id, ENVELOPE_ID, 'combined');
        } catch (AuraHandledException e) {
            thrown = true;
        }
        System.assert(thrown, 'Only numeric document ids are allowed');
    }

    @isTest
    static void rejectsEnvelopeNotWaitingForSigning() {
        Boolean otherEnvelope = false;
        try {
            DocuSignDocumentViewerController.getEnvelopeDocumentContent(getCase().Id, 'another-envelope', '1');
        } catch (AuraHandledException e) {
            otherEnvelope = true;
        }
        System.assert(otherEnvelope, 'An envelope that is not on this Case must be rejected');

        dfsle__EnvelopeStatus__c envelope = [SELECT Id FROM dfsle__EnvelopeStatus__c LIMIT 1];
        envelope.dfsle__Status__c = 'Completed';
        update envelope;
        Boolean completed = false;
        try {
            DocuSignDocumentViewerController.getEnvelopeDocumentContent(getCase().Id, ENVELOPE_ID, '1');
        } catch (AuraHandledException e) {
            completed = true;
        }
        System.assert(completed, 'A Completed envelope is no longer waiting for signing');
    }

    // ---------- download audit (Customer_Pages_Audit_Trail__c) ----------
    @isTest
    static void logsOneAuditRecordPerDownloadedFile() {
        Case c = [SELECT Id, CaseNumber, Type, Account.CIF__pc FROM Case LIMIT 1];
        Test.startTest();
        Integer created = DocuSignDocumentViewerController.logDocumentsDownloaded(
            c.Id, new List<String>{ 'Loan Application Form_ila', ' ', 'Tax Invoice - ila' });
        Test.stopTest();

        System.assertEquals(2, created, 'One record per file name; blank names are ignored');
        List<Customer_Pages_Audit_Trail__c> audits = [
            SELECT Customer_CIF__c, Case_Number__c, Case_Type__c, User__c, File_Name__c, Page_Name__c, User_Action__c
            FROM Customer_Pages_Audit_Trail__c ORDER BY File_Name__c
        ];
        System.assertEquals(2, audits.size());
        System.assertEquals('Loan Application Form_ila', audits[0].File_Name__c);
        System.assertEquals('Tax Invoice - ila', audits[1].File_Name__c);
        for (Customer_Pages_Audit_Trail__c a : audits) {
            System.assertEquals('123456', a.Customer_CIF__c);
            System.assertEquals(c.CaseNumber, a.Case_Number__c);
            System.assertEquals(String.isNotBlank(c.Type) ? c.Type : 'New Loan / Finance Application', a.Case_Type__c);
            System.assertEquals(UserInfo.getUserId(), a.User__c);
            System.assertEquals('Downloaded', a.User_Action__c);
            System.assertEquals('Specific Case Detail', a.Page_Name__c);
        }
    }

    @isTest
    static void rejectsDownloadAuditWithoutFiles() {
        Boolean rejected = false;
        try {
            DocuSignDocumentViewerController.logDocumentsDownloaded(getCase().Id, new List<String>{ '' });
        } catch (AuraHandledException e) {
            rejected = true;
        }
        System.assert(rejected, 'A download without file names must be rejected');
        System.assertEquals(0, [SELECT COUNT() FROM Customer_Pages_Audit_Trail__c]);
    }
}
